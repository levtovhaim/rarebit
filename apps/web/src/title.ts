// The tab's title: while a player is in a room, the room code comes first, so a player with several tabs
// open finds the game's room among them; outside a room, the page's own title (index.html sets it).
import { useEffect, useState } from "react";

/** The tab title for a room code, or the page's own title when there's no room. */
export function tabTitle(base: string, roomCode: string | null): string {
  return roomCode ? `${roomCode} · ${base}` : base;
}

/** Keeps the tab title on the room code while there is one, and puts the page's own title back after. */
export function useTabTitle(roomCode: string | null): void {
  // The title the page loaded with, read once: the one to put back when the player leaves the room.
  const [base] = useState(() => document.title);
  useEffect(() => {
    document.title = tabTitle(base, roomCode);
    return () => {
      document.title = base;
    };
  }, [base, roomCode]);
}
