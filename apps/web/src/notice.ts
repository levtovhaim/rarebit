// The notice at the top of the page while the connection is being restored (screens.tsx, Reconnecting), and
// how long it stays. A game pod that drains moves its players to another one (server:draining, ADR 0149), and
// the page reconnects after a random wait of up to 2 s (connection.ts), often a fraction of a second: the
// notice came and went before anyone could read it. So it stays up for at least NOTICE_MIN_MS from when it
// first shows, and for as long as the reconnect takes. When the connection is back within that time, it says
// so for the rest of it, rather than still saying "reconnecting".
//
// It never hides a later state. A new reconnect shows at once, with a minimum of its own. With the seat gone
// (the game refused the resume, or the player left) it goes at once, so the screen that says what happened
// shows. It's drawn over the page (styles.css, .banner), so it moves nothing when it comes or goes.
import { useEffect, useLayoutEffect, useState } from "react";
import type { State } from "./store";

/**
 * The notice's shortest time on screen. A player mid-round looks at the letter and the answer field, not the
 * top of the screen: about a second to notice the change there, then about a second and a half to read its
 * four words, and a margin. Not longer, because the line it covers (the round, the points) should be back
 * soon; the notice has its own way out, so the one it covers is never out of reach.
 */
export const NOTICE_MIN_MS = 3500;

export type NoticeReason = "dropped" | "draining";

/** The notice to draw: why the connection went, and whether it's back already. */
export interface Notice {
  reason: NoticeReason;
  back: boolean;
}

/** The parts of the page's state the notice reads. */
export type NoticeState = Pick<State, "connection" | "reconnectReason" | "seat">;

/** The notice for the state alone, with no minimum: while a seated player's connection is being restored. */
export function liveNotice(state: NoticeState): Notice | null {
  if (state.connection !== "reconnecting" || !state.seat) return null;
  return { reason: state.reconnectReason ?? "dropped", back: false };
}

const same = (a: Notice | null, b: Notice | null) => a === b || (a !== null && b !== null && a.reason === b.reason && a.back === b.back);

/**
 * Keeps the notice up for its minimum. `update` takes the state each time it changes; `show` is called with
 * the notice to draw whenever that changes, from `update` or, when the minimum runs out, from a timer.
 */
export class NoticeHold {
  private notice: Notice | null = null;
  /** Until when (Date.now()) the notice on screen stays at least. */
  private until = 0;
  private timer: ReturnType<typeof setTimeout> | undefined;

  constructor(
    private readonly show: (notice: Notice | null) => void,
    private readonly minMs = NOTICE_MIN_MS,
  ) {}

  update(state: NoticeState): void {
    this.stop();
    const live = liveNotice(state);
    const now = Date.now();
    if (live) {
      // A notice that wasn't up, or that says something new, gets its whole minimum from now.
      if (!this.notice || this.notice.back || this.notice.reason !== live.reason) this.until = now + this.minMs;
      this.set(live);
    } else if (state.seat && this.notice && now < this.until) {
      this.set({ reason: this.notice.reason, back: true });
      this.timer = setTimeout(() => {
        this.timer = undefined;
        this.set(null);
      }, this.until - now);
    } else {
      this.set(null);
    }
  }

  /** Stops the timer; the notice stays as it is until the next update. */
  stop(): void {
    clearTimeout(this.timer);
    this.timer = undefined;
  }

  private set(next: Notice | null): void {
    if (same(next, this.notice)) return;
    this.notice = next;
    this.show(next);
  }
}

/**
 * The notice to draw for the page's state. It's worked out before the browser paints (a layout effect), so
 * no frame shows the notice out of step with the screen under it.
 */
export function useReconnectNotice(state: NoticeState): Notice | null {
  const [notice, setNotice] = useState<Notice | null>(null);
  const [hold] = useState(() => new NoticeHold(setNotice));
  const { connection, reconnectReason, seat } = state;
  useLayoutEffect(() => hold.update({ connection, reconnectReason, seat }), [hold, connection, reconnectReason, seat]);
  useEffect(() => () => hold.stop(), [hold]);
  return notice;
}
