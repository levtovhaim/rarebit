// A new game with the same players, after the game ended (ADR 0123).
import type { RoomSnapshot } from "./protocol";

/** Who already moved to the new game, by nickname, in the order they asked. */
export function waitingForRematch(room: Pick<RoomSnapshot, "players" | "rematch">): string[] {
  return (room.rematch?.players ?? []).flatMap((id) => room.players.find((p) => p.id === id)?.nickname ?? []);
}

/** Whether a player of the ended room moved to the new game: the final ranking says so beside them. */
export function inRematch(room: Pick<RoomSnapshot, "rematch">, playerId: string): boolean {
  return room.rematch?.players.includes(playerId) ?? false;
}
