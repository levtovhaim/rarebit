// The part of the page a player can see, for a round (ADR 0145). When the phone's own keyboard opens, the
// visible area shrinks to what's above it. Android's Chrome and Firefox resize the page to it
// (interactive-widget=resizes-content in index.html), but iOS Safari doesn't: it keeps the page's height,
// lays the keyboard over it, and scrolls the page to show the field, which pushes the letter, the category
// and the clock off the top. So a round sizes itself to the visual viewport, from the VisualViewport API:
// its height and how far it's scrolled into the page, as two CSS variables the round's sheet reads
// (styles.css, .sheet-round). Set through the CSSOM, which the page's Content-Security-Policy allows.
import { useLayoutEffect } from "react";

/** The fields of window.visualViewport this reads. */
export interface Viewport {
  height: number;
  offsetTop: number;
  scale: number;
}

/** The CSS variables a round reads; unset (null) means the page's own height (100dvh), from the top. */
export interface ViewportVars {
  "--vvh": string;
  "--vv-top": string;
}

/**
 * The variables for a visual viewport. A pinch zoom shrinks the visual viewport too, but there the player
 * wants the page larger, not refitted into the zoomed area: past a scale of 1 the round keeps the page's own
 * size (and the browser pans as it does on any page).
 */
export function viewportVars(v: Viewport): ViewportVars | null {
  if (!(v.scale <= 1.01) || !(v.height > 0)) return null;
  return { "--vvh": `${Math.round(v.height)}px`, "--vv-top": `${Math.max(0, Math.round(v.offsetTop))}px` };
}

const NAMES = ["--vvh", "--vv-top"] as const;

/** What watchViewport needs of window.visualViewport and of an element's style. */
export interface VisualViewportLike extends Viewport {
  addEventListener(type: "resize" | "scroll", listener: () => void): void;
  removeEventListener(type: "resize" | "scroll", listener: () => void): void;
}
export interface StyleLike {
  setProperty(name: string, value: string): void;
  removeProperty(name: string): void;
}

/**
 * Keeps the visual viewport's variables on a style, now and on every resize or scroll of the viewport;
 * returns what stops it, which also removes them.
 */
export function watchViewport(vv: VisualViewportLike, style: StyleLike): () => void {
  const update = () => {
    const vars = viewportVars(vv);
    for (const name of NAMES) {
      if (vars) style.setProperty(name, vars[name]);
      else style.removeProperty(name);
    }
  };
  update();
  vv.addEventListener("resize", update);
  vv.addEventListener("scroll", update);
  return () => {
    vv.removeEventListener("resize", update);
    vv.removeEventListener("scroll", update);
    for (const name of NAMES) style.removeProperty(name);
  };
}

/** While mounted, keeps the visual viewport's variables on the document's root element. */
export function useViewportVars(): void {
  useLayoutEffect(() => {
    const vv = typeof window === "undefined" ? undefined : window.visualViewport;
    return vv ? watchViewport(vv, document.documentElement.style) : undefined;
  }, []);
}
