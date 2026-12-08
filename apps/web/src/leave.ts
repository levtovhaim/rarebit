// Leaving a game in progress (ADR 0131): the seat is given up for good. The leaver keeps the points
// already won, ranks after everyone who stayed and can't win; a room with no person left ends.
import type { PublicPlayer, RoomSnapshot } from "./protocol";

/** Whether leaving now gives up the seat for good: once round 1 has started, until the final ranking. */
export function costsTheSeat(room: Pick<RoomSnapshot, "round" | "phase"> | null): boolean {
  return room !== null && room.round > 0 && room.phase !== "ended";
}

/** Whether no other person is still in the room (bots don't count): this player leaving ends the game. */
export function lastPerson(room: Pick<RoomSnapshot, "players">, myId: string | undefined): boolean {
  return !room.players.some((p) => p.id !== myId && p.bot !== true && !p.left);
}

/**
 * The ranking as the game ranks it: everyone who stayed by score, then fewer strikes, then name; those who
 * left after them, the same way, with their points.
 */
export function ranking<P extends Pick<PublicPlayer, "nickname" | "score" | "strikes" | "left">>(players: readonly P[]): P[] {
  return [...players].sort(
    (a, b) =>
      Number(a.left) - Number(b.left) || b.score - a.score || a.strikes - b.strikes || a.nickname.localeCompare(b.nickname, "he"),
  );
}
