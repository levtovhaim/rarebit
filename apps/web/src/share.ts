// Sending a private room's join link from the lobby. The phone's share sheet where there is one, else
// the clipboard, else the browser's copy command on the link shown on the page, else the player copies
// it by hand from that field, already selected.
//
// navigator.share and navigator.clipboard exist only in a secure context (HTTPS, or localhost). On a
// plain-HTTP address, which a phone on the local network or an HTTP-only load balancer gives, both are
// missing, and only the copy command is left: so the link is always on the page too.

export interface LinkToShare {
  title: string;
  text: string;
  url: string;
}

/** What happened: the sheet took it, the player closed the sheet, the link is copied, or they copy it. */
export type Shared = "shared" | "dismissed" | "copied" | "manual";

/** The ways this page has; a missing one is skipped. */
export interface ShareWays {
  share?: (data: LinkToShare) => Promise<void>;
  canShare?: (data: LinkToShare) => boolean;
  writeText?: (text: string) => Promise<void>;
  /** Selects the link on the page and runs the browser's copy command; whether it copied. */
  copyField: () => boolean;
}

export async function shareLink(data: LinkToShare, ways: ShareWays): Promise<Shared> {
  if (ways.share && (ways.canShare?.(data) ?? true)) {
    try {
      await ways.share(data);
      return "shared";
    } catch (err) {
      // The player closed the sheet: that was their choice. Any other refusal (a share target that
      // failed, no tap behind the call): copy the link instead.
      if ((err as { name?: unknown } | null)?.name === "AbortError") return "dismissed";
    }
  }
  if (ways.writeText) {
    try {
      await ways.writeText(data.url);
      return "copied";
    } catch {
      // refused (a permission, a page out of focus): the copy command below may still work
    }
  }
  return ways.copyField() ? "copied" : "manual";
}

type ShareNavigator = {
  share?: (data: LinkToShare) => Promise<void>;
  canShare?: (data: LinkToShare) => boolean;
  clipboard?: { writeText?: (text: string) => Promise<void> };
};

/** The ways the browser gives this page, bound to it; none of them outside a secure context. */
export function browserWays(nav: ShareNavigator, copyField: () => boolean): ShareWays {
  const clipboard = nav.clipboard;
  return {
    share: typeof nav.share === "function" ? (d) => nav.share!(d) : undefined,
    canShare: typeof nav.canShare === "function" ? (d) => nav.canShare!(d) : undefined,
    writeText: typeof clipboard?.writeText === "function" ? (t) => clipboard.writeText!(t) : undefined,
    copyField,
  };
}

/**
 * Selects all of an input's text and asks the browser to copy the selection. Deprecated, but it works
 * on plain HTTP, as long as it runs within the player's tap.
 */
export function copyFromInput(input: HTMLInputElement | null): boolean {
  if (!input) return false;
  input.focus();
  input.select();
  input.setSelectionRange(0, input.value.length);
  try {
    return document.execCommand("copy");
  } catch {
    return false;
  }
}
