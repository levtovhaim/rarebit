// The privacy notice and the terms of use, at #privacy: the home screen links to it, and the link works
// under any path prefix with no server route (the fragment never leaves the browser). The text is in the
// locale (src/locales/he.ts → legal), with the list of what in the code it describes: change them together.
import { useEffect, useState } from "react";
import { locale } from "./locale";

export const LEGAL_HASH = "#privacy";

/** Whether an address's fragment opens the page. */
export function isLegalHash(hash: string): boolean {
  return hash === LEGAL_HASH;
}

/** The page is open while the address ends in #privacy; the back button and the back link close it. */
export function useLegalPage(): boolean {
  const [open, setOpen] = useState(() => isLegalHash(location.hash));
  useEffect(() => {
    const onHash = () => {
      const next = isLegalHash(location.hash);
      setOpen(next);
      // The back link goes to "#": leave the address clean, as a reload or a share would want it.
      if (!next && location.href.endsWith("#")) history.replaceState(null, "", location.pathname + location.search);
    };
    addEventListener("hashchange", onHash);
    return () => removeEventListener("hashchange", onHash);
  }, []);
  return open;
}

/** The page's text, and the code's repository it points questions to (the same in every language). */
export const LEGAL = { ...locale.legal, repository: "https://github.com/levtovhaim/rarebit" };
