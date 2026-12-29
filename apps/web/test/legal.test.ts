// The information pages (src/legal.ts): the privacy notice with the terms, and the accessibility statement.
// Which address opens each, what it renders, what the privacy law wants in the notice (ADR 0197), and the home
// screen's links to them. The browser tests open both from the home screen and run axe on them (tests/e2e).
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { GameConnection } from "../src/connection";
import { T } from "../src/copy";
import { ACCESSIBILITY, ACCESSIBILITY_HASH, CONTACT_EMAIL, infoPage, LEGAL, LEGAL_HASH } from "../src/legal";
import { Accessibility, Home, Legal } from "../src/screens";
import { initialState } from "../src/store";

describe("the address that opens a page", () => {
  it.each<[string, ReturnType<typeof infoPage>]>([
    ["#privacy", "legal"],
    ["#accessibility", "accessibility"],
    ["", null],
    ["#", null],
    ["#Privacy", null],
    ["#privacy-x", null],
    ["#accessibility/", null],
  ])("%j → %s", (hash, page) => {
    expect(infoPage(hash)).toBe(page);
  });
});

describe.each([
  { name: "privacy and terms", text: LEGAL, html: renderToStaticMarkup(createElement(Legal)) },
  { name: "accessibility", text: ACCESSIBILITY, html: renderToStaticMarkup(createElement(Accessibility)) },
])("the $name page", ({ text, html }) => {
  it("has one heading, then a heading per section and the contact", () => {
    expect(html.match(/<h1[ >]/g)).toHaveLength(1);
    expect(html).toContain(`>${text.title}</h1>`);
    expect(html.match(/<h2 /g)).toHaveLength(text.sections.length + 1);
    for (const s of text.sections) expect(html).toContain(`>${s.title}</h2>`);
    expect(html).toContain(`>${text.contactTitle}</h2>`);
  });

  it("shows every item, with no empty line, and its date", () => {
    const items = text.sections.flatMap((s) => s.items);
    expect(items.every((i) => i.trim().length > 20)).toBe(true);
    expect(html.match(/<li>/g)).toHaveLength(items.length);
    expect(html).toContain(`<span>${text.updated}</span>`);
  });

  it("gives a private address to write to, and leads back to the game without leaving the page", () => {
    expect(html).toContain(`<a href="mailto:${CONTACT_EMAIL}" dir="ltr">${CONTACT_EMAIL}</a>`);
    expect(html).toContain(`href="#"`);
  });
});

describe("the contact", () => {
  it("is a real address, not a placeholder", () => {
    expect(CONTACT_EMAIL).toMatch(/^[^\s@]+@[^\s@]+\.[a-z]{2,}$/);
    expect(CONTACT_EMAIL).not.toMatch(/@example\.|\.(example|invalid|test)$/);
    expect(JSON.stringify(LEGAL), "who runs the site").not.toContain("שם המפעיל");
  });
});

describe("the privacy notice", () => {
  // Section 11 of the Privacy Protection Law: what a person is told when their information is asked for.
  it.each([
    ["who holds the information", "את האתר מפעיל"],
    ["that nothing has to be given, and what follows", "אין חובה חוקית למסור לנו מידע"],
    ["what it's for", "המידע משמש רק"],
    ["who else sees it", "רואים אותו"],
    ["the right to see it and have it corrected", "לבקש לראות את המידע שנשמר עליכם, ולבקש לתקן"],
  ])("says %s", (_what, words) => {
    expect(LEGAL.sections.flatMap((s) => s.items).join("\n")).toContain(words);
  });

  it("links the repository without a referrer", () => {
    expect(renderToStaticMarkup(createElement(Legal))).toContain(`href="${LEGAL.repository}" dir="ltr" rel="noreferrer"`);
  });
});

describe("the home screen", () => {
  (globalThis as { location?: unknown }).location = { origin: "https://rarebit.example", pathname: "/", search: "" };
  const state = { ...initialState, connection: "online" as const };
  const html = renderToStaticMarkup(createElement(Home, { state, conn: {} as GameConnection, askLeave: () => {}, prefillCode: null }));

  it("links to both pages by their fragments, so they work under any path prefix", () => {
    expect(LEGAL_HASH).toBe("#privacy");
    expect(ACCESSIBILITY_HASH).toBe("#accessibility");
    expect(html).toContain(`<a class="quiet-link" href="#privacy">${LEGAL.link}</a>`);
    expect(html).toContain(`<a class="quiet-link" href="#accessibility">${ACCESSIBILITY.link}</a>`);
  });

  it("says beside the nickname field that a real name isn't needed and who sees it", () => {
    expect(html).toContain('aria-describedby="nickname-rule nickname-note"');
    expect(html).toContain(`<small id="nickname-note" class="field-note">${T.nicknameNote}</small>`);
  });
});
