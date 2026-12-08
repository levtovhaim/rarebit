// The privacy and terms page (src/legal.ts): which address opens it, what it renders, and the home
// screen's link to it. The browser tests open it from the home screen and run axe on it (tests/e2e).
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { GameConnection } from "../src/connection";
import { isLegalHash, LEGAL, LEGAL_HASH } from "../src/legal";
import { Home, Legal } from "../src/screens";
import { initialState } from "../src/store";

describe("the address that opens the page", () => {
  it.each<[string, boolean]>([
    ["#privacy", true],
    ["", false],
    ["#", false],
    ["#Privacy", false],
    ["#privacy-x", false],
  ])("%j → %s", (hash, open) => {
    expect(isLegalHash(hash)).toBe(open);
  });
});

describe("the page", () => {
  const html = renderToStaticMarkup(createElement(Legal));

  it("has one heading, then a heading per section and the questions", () => {
    expect(html.match(/<h1[ >]/g)).toHaveLength(1);
    expect(html).toContain(`>${LEGAL.title}</h1>`);
    expect(html.match(/<h2 /g)).toHaveLength(LEGAL.sections.length + 1);
    for (const s of LEGAL.sections) expect(html).toContain(`>${s.title}</h2>`);
  });

  it("names every kept item, with no empty line", () => {
    const items = LEGAL.sections.flatMap((s) => s.items);
    expect(items.every((i) => i.trim().length > 20)).toBe(true);
    expect(html.match(/<li>/g)).toHaveLength(items.length);
  });

  it("links the repository without a referrer, and back to the game without leaving the page", () => {
    expect(html).toContain(`href="${LEGAL.repository}" dir="ltr" rel="noreferrer"`);
    expect(html).toContain(`href="#"`);
  });
});

describe("the home screen", () => {
  it("links to the page by its fragment, so it works under any path prefix", () => {
    (globalThis as { location?: unknown }).location = { origin: "https://rarebit.example", pathname: "/", search: "" };
    const state = { ...initialState, connection: "online" as const };
    const props = { state, conn: {} as GameConnection, askLeave: () => {}, prefillCode: null };
    const html = renderToStaticMarkup(createElement(Home, props));
    expect(LEGAL_HASH).toBe("#privacy");
    expect(html).toContain(`<a class="quiet-link" href="#privacy">${LEGAL.link}</a>`);
  });
});
