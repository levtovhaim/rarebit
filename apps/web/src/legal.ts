// The site's two information pages: the privacy notice with the terms of use, at #privacy, and the
// accessibility statement, at #accessibility. The home screen links to both, and a link works under any path
// prefix with no server route (the fragment never leaves the browser). Their texts are in the locale
// (src/locales/he.ts → legal, accessibility), with the list of what in the code each describes: change them together.
import { useEffect, useState } from "react";
import { locale } from "./locale";

export const LEGAL_HASH = "#privacy";
export const ACCESSIBILITY_HASH = "#accessibility";

export type InfoPage = "legal" | "accessibility";

/** The page an address's fragment opens, if any. */
export function infoPage(hash: string): InfoPage | null {
  if (hash === LEGAL_HASH) return "legal";
  return hash === ACCESSIBILITY_HASH ? "accessibility" : null;
}

/** A page is open while the address ends in its fragment; the back button and the back link close it. */
export function useInfoPage(): InfoPage | null {
  const [page, setPage] = useState(() => infoPage(location.hash));
  useEffect(() => {
    const onHash = () => {
      const next = infoPage(location.hash);
      setPage(next);
      // The back link goes to "#": leave the address clean, as a reload or a share would want it.
      if (!next && location.href.endsWith("#")) history.replaceState(null, "", location.pathname + location.search);
    };
    addEventListener("hashchange", onHash);
    return () => removeEventListener("hashchange", onHash);
  }, []);
  return page;
}

/**
 * Where a player writes in private: to see or correct what is kept about them, to have a name taken down, or
 * about something inaccessible (docs/runbooks/site-requests.md). The privacy law wants it beside the name of
 * who runs the site, which is in the locale (legal.operator). A public issue can't stand in for it.
 */
export const CONTACT_EMAIL = "contact@immortabyte.com";

/** The page's text, and the code's repository it points questions to (the same in every language). */
export const LEGAL = { ...locale.legal, repository: "https://github.com/levtovhaim/rarebit" };
export const ACCESSIBILITY = locale.accessibility;
