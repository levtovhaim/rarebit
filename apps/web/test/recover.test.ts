// The page's guard against a version mix during a rollout (public/recover.js, ADR 0147): the file itself,
// run in a sandbox once per page load, with a window, a document and a sessionStorage that last across
// the loads of one tab. The browser tests play it in real browsers (tests/e2e/specs/rollout.spec.ts).
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { createContext, runInContext } from "node:vm";
import { describe, expect, it } from "vitest";

const root = fileURLToPath(new URL("..", import.meta.url));
const source = readFileSync(`${root}public/recover.js`, "utf8");
const ORIGIN = "https://game.example";

type Listener = (event: unknown) => void;

/** A tab: what lasts across its page loads (sessionStorage, the clock), and the loads themselves. */
class Tab {
  now = 1_800_000_000_000;
  store = new Map<string, string>();
  storageBroken = false;
  reloads = 0;

  readonly sessionStorage = {
    getItem: (k: string) => {
      if (this.storageBroken) throw new Error("SecurityError");
      return this.store.get(k) ?? null;
    },
    setItem: (k: string, v: string) => {
      if (this.storageBroken) throw new Error("QuotaExceededError");
      this.store.set(k, v);
    },
    removeItem: (k: string) => {
      if (this.storageBroken) throw new Error("SecurityError");
      this.store.delete(k);
    },
  };

  /** One page load: recover.js runs, as the page's first script. */
  load(opts: { readyState?: "loading" | "interactive" } = {}): Page {
    return new Page(this, opts.readyState ?? "interactive");
  }
}

interface Part {
  which: string;
  hidden: boolean;
  bound: boolean;
  clicks: Listener[];
}

class Page {
  readonly timers: { fn: () => void; ms: number }[] = [];
  private readonly windowListeners = new Map<string, Listener[]>();
  private readonly documentListeners = new Map<string, Listener[]>();
  readonly parts: Part[] = ["wait", "failed", "stale", "reload"].map((which) => ({ which, hidden: true, bound: false, clicks: [] }));
  readonly notice = { hidden: true };
  readyState: string;

  constructor(
    private readonly tab: Tab,
    readyState: string,
  ) {
    this.readyState = readyState;
    const on = (map: Map<string, Listener[]>) => (type: string, fn: Listener) => map.set(type, [...(map.get(type) ?? []), fn]);
    const elementOf = (p: Part) => ({
      get hidden() {
        return p.hidden;
      },
      set hidden(v: boolean) {
        p.hidden = v;
      },
      getAttribute: (name: string) => (name === "data-recover" ? p.which : null),
      hasAttribute: (name: string) => name === "data-bound" && p.bound,
      setAttribute: (name: string) => {
        if (name === "data-bound") p.bound = true;
      },
      addEventListener: (type: string, fn: Listener) => {
        if (type === "click") p.clicks.push(fn);
      },
    });
    const notice = this.notice;
    const parts = this.parts;
    const noticeElement = {
      get hidden() {
        return notice.hidden;
      },
      set hidden(v: boolean) {
        notice.hidden = v;
      },
      querySelectorAll: (sel: string) => (sel === "[data-recover]" ? parts.map(elementOf) : []),
      querySelector: (sel: string) => (sel === '[data-recover="reload"]' ? elementOf(parts[3]!) : null),
    };
    const page = this;
    const window = {
      addEventListener: on(this.windowListeners),
      sessionStorage: tab.sessionStorage,
      location: {
        href: `${ORIGIN}/pr-12/?room=ABC234`,
        origin: ORIGIN,
        reload: () => {
          tab.reloads += 1;
        },
      },
      setTimeout: (fn: () => void, ms: number) => {
        page.timers.push({ fn, ms });
        return page.timers.length;
      },
    };
    const document = {
      get readyState() {
        return page.readyState;
      },
      addEventListener: on(this.documentListeners),
      getElementById: (id: string) => (id === "recover" && page.readyState !== "loading" ? noticeElement : null),
    };
    const context = createContext({ window, document, URL, Date: { now: () => tab.now } });
    runInContext(source, context, { filename: "recover.js" });
  }

  private fire(map: Map<string, Listener[]>, type: string, event: unknown = {}): void {
    for (const fn of map.get(type) ?? []) fn(event);
  }

  /** A file of the page failed to load: the error event, as the window's capture listener gets it. */
  failed(target: object): void {
    this.fire(this.windowListeners, "error", { target });
  }
  /** The page's load event: every file it named has loaded or failed. */
  loaded(): void {
    this.fire(this.windowListeners, "load");
  }
  preloadError(): void {
    this.fire(this.windowListeners, "vite:preloadError");
  }
  parsed(): void {
    this.readyState = "interactive";
    this.fire(this.documentListeners, "DOMContentLoaded");
  }
  /** The parts of the notice a player sees, or [] when it's hidden. */
  shown(): string[] {
    return this.notice.hidden ? [] : this.parts.filter((p) => !p.hidden).map((p) => p.which);
  }
  clickReload(): void {
    for (const fn of this.parts[3]!.clicks) fn({});
  }
}

const script = (path: string, origin = ORIGIN) => ({ nodeType: 1, tagName: "SCRIPT", src: `${origin}${path}` });
const link = (rel: string, path: string) => ({ nodeType: 1, tagName: "LINK", rel, href: `${ORIGIN}${path}` });
const ENTRY = script("/pr-12/assets/index-Ab12Cd34.js");
const run = (tab: Tab) => JSON.parse(tab.store.get("rarebit.recover") ?? "null") as { first: number; tries: number } | null;

describe("a file of the page that fails while the page loads", () => {
  it("shows the notice and reloads the page after 1 s", () => {
    const tab = new Tab();
    const page = tab.load();
    page.failed(ENTRY);
    expect(page.shown()).toEqual(["wait"]);
    expect(page.timers.map((t) => t.ms)).toEqual([1000]);
    expect(tab.reloads).toBe(0);
    page.timers[0]!.fn();
    expect(tab.reloads).toBe(1);
    expect(run(tab)).toEqual({ first: tab.now, tries: 1 });
  });

  it("waits longer before each reload of a run, then gives up after 3 minutes and offers a button", () => {
    const tab = new Tab();
    const first = tab.now;
    const waits: number[] = [];
    let page = tab.load();
    page.failed(ENTRY);
    while (page.timers.length > 0) {
      waits.push(page.timers[0]!.ms);
      tab.now += page.timers[0]!.ms + 700; // the wait, then the next load up to its failure
      page.timers[0]!.fn();
      page = tab.load();
      page.failed(ENTRY);
    }
    expect(waits.slice(0, 6)).toEqual([1000, 2000, 4000, 8000, 15000, 15000]);
    expect(waits.slice(4).every((ms) => ms === 15000)).toBe(true);
    expect(tab.now - first).toBeGreaterThanOrEqual(180_000);
    expect(tab.now - first).toBeLessThan(180_000 + 15_700);
    expect(tab.reloads).toBe(waits.length);
    // At 0.7 s a load: failures at 0, 1.7, 4.4, 9.1, 17.8 s, then every 15.7 s up to 174.8 s; 190.5 s gives up.
    expect(waits.length).toBe(15);
    // Given up: the button, no timer, no reload by itself.
    expect(page.shown()).toEqual(["failed", "reload"]);
    page.clickReload();
    expect(tab.reloads).toBe(waits.length + 1);
    expect(run(tab), "a reload the player asked for starts a new run").toBeNull();
  });

  it("schedules one reload for any number of failed files in one load", () => {
    const tab = new Tab();
    const page = tab.load();
    page.failed(ENTRY);
    page.failed(link("stylesheet", "/pr-12/assets/index-Ef56.css"));
    page.preloadError();
    expect(page.timers).toHaveLength(1);
    expect(run(tab)?.tries).toBe(1);
  });

  it("counts the page's script, its stylesheet, a module preload and Vite's lazy-import event, under any prefix", () => {
    const failures: [string, (p: Page) => void][] = [
      ["module script", (p) => p.failed(script("/assets/index-Ab12.js"))],
      ["stylesheet", (p) => p.failed(link("stylesheet", "/a/b/assets/index-Ef56.css"))],
      ["module preload", (p) => p.failed(link("modulepreload", "/assets/vendor-Gh78.js"))],
      ["lazy import", (p) => p.preloadError()],
    ];
    for (const [what, fail] of failures) {
      const page = new Tab().load();
      fail(page);
      expect(page.timers.map((t) => t.ms), what).toEqual([1000]);
    }
  });

  it("ignores what isn't a file of the page: other links, other paths, other sites, script errors", () => {
    const tab = new Tab();
    const page = tab.load();
    page.failed(link("icon", "/assets/icon-Ab12.svg"));
    page.failed(link("preload", "/assets/font-Ab12.woff2"));
    page.failed({ nodeType: 1, tagName: "IMG", src: `${ORIGIN}/assets/x-Ab12.png` });
    page.failed(script("/recover.js"));
    page.failed(script("/assets/sub/index-Ab12.js"));
    page.failed(script("/assets/index-Ab12.js", "https://cdn.example"));
    page.failed({ nodeType: 1, tagName: "SCRIPT", src: "" });
    page.failed({}); // an exception in a script: the event's target is the window
    page.failed(null as unknown as object);
    expect(page.timers).toEqual([]);
    expect(page.shown()).toEqual([]);
    expect(run(tab)).toBeNull();
  });

  it("shows the notice once the body is parsed, if it failed before", () => {
    const tab = new Tab();
    const page = tab.load({ readyState: "loading" });
    page.failed(link("stylesheet", "/assets/index-Ef56.css"));
    expect(page.timers.map((t) => t.ms), "the reload doesn't wait for the body").toEqual([1000]);
    expect(page.shown()).toEqual([]);
    page.parsed();
    expect(page.shown()).toEqual(["wait"]);
  });
});

describe("the run of reloads", () => {
  it("ends with a load that succeeds: the next failure starts at 1 s again", () => {
    const tab = new Tab();
    let page = tab.load();
    page.failed(ENTRY);
    page.loaded();
    page.timers[0]!.fn();
    tab.now += 3000;
    page = tab.load();
    page.failed(ENTRY);
    expect(page.timers.map((t) => t.ms)).toEqual([2000]);
    page.loaded();
    page.timers[0]!.fn();
    tab.now += 4000;
    page = tab.load();
    page.loaded();
    expect(page.shown()).toEqual([]);
    expect(run(tab)).toBeNull();
    tab.now += 60_000;
    page = tab.load();
    page.failed(ENTRY);
    expect(page.timers.map((t) => t.ms)).toEqual([1000]);
  });

  it("starts over when the run in storage is long over, or from the future", () => {
    for (const first of [-(180_000 + 60_001), 5 * 60_000]) {
      const tab = new Tab();
      tab.store.set("rarebit.recover", JSON.stringify({ first: tab.now + first, tries: 9 }));
      const page = tab.load();
      page.failed(ENTRY);
      expect(page.timers.map((t) => t.ms), `first ${first} ms from now`).toEqual([1000]);
      expect(run(tab)).toEqual({ first: tab.now, tries: 1 });
    }
  });

  it("starts over when storage holds something else", () => {
    for (const value of ["{", "[]", '{"first":"x","tries":1}', "null"]) {
      const tab = new Tab();
      tab.store.set("rarebit.recover", value);
      const page = tab.load();
      page.failed(ENTRY);
      expect(page.timers.map((t) => t.ms), value).toEqual([1000]);
    }
  });

  it("never reloads by itself without sessionStorage: it can't count", () => {
    const tab = new Tab();
    tab.storageBroken = true;
    const page = tab.load();
    page.failed(ENTRY);
    expect(page.timers).toEqual([]);
    expect(page.shown()).toEqual(["failed", "reload"]);
    page.clickReload();
    expect(tab.reloads).toBe(1);
  });
});

describe("a file that fails after the page has loaded", () => {
  it("never reloads the page under the player: the notice offers a button", () => {
    const tab = new Tab();
    const page = tab.load();
    page.loaded();
    page.failed(link("stylesheet", "/assets/late-Ab12.css"));
    page.preloadError();
    expect(page.timers).toEqual([]);
    expect(tab.reloads).toBe(0);
    expect(page.shown()).toEqual(["stale", "reload"]);
    expect(run(tab)).toBeNull();
    page.clickReload();
    expect(tab.reloads).toBe(1);
  });

  it("binds the button once, however often the notice shows", () => {
    const page = new Tab().load();
    page.loaded();
    for (let i = 0; i < 3; i++) page.failed(ENTRY);
    expect(page.parts[3]!.clicks).toHaveLength(1);
  });
});

describe("the page shell (index.html)", () => {
  const html = readFileSync(`${root}index.html`, "utf8");

  it("loads recover.js as the head's first script, a plain one (Vite adds the page's own files after it)", () => {
    const head = html.slice(0, html.indexOf("</head>"));
    expect(/<script\b[^>]*>/.exec(head)?.[0]).toBe('<script src="/recover.js">');
    expect(head).not.toMatch(/<link\b[^>]*rel="(stylesheet|modulepreload)"/);
  });

  it("has the notice recover.js shows: hidden, with each of its parts", () => {
    const notice = /<div id="recover"[^>]*>([\s\S]*?)<\/div>/.exec(html);
    expect(notice?.[0]).toMatch(/^<div id="recover" class="banner recover" role="status" hidden>/);
    const parts = [...notice![1]!.matchAll(/data-recover="([a-z]+)" hidden>%LOCALE_RECOVER_([A-Z]+)%</g)].map((m) => [m[1], m[2]]);
    expect(parts).toEqual([
      ["wait", "WAIT"],
      ["failed", "FAILED"],
      ["stale", "STALE"],
      ["reload", "RELOAD"],
    ]);
  });
});
