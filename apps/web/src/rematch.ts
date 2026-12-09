// A new game with the same players, after the game ended (ADR 0123).
import type { PublicPlayer, RoomSnapshot } from "./protocol";

/**
 * Who already moved to the new game, by name, in the order they asked. `name` gives the name to show:
 * the nickname, unless this phone muted the player (ADR 0134).
 */
export function waitingForRematch(
  room: Pick<RoomSnapshot, "players" | "rematch">,
  name: (p: Pick<PublicPlayer, "id" | "nickname">) => string = (p) => p.nickname,
): string[] {
  return (room.rematch?.players ?? []).flatMap((id) => {
    const p = room.players.find((q) => q.id === id);
    return p ? [name(p)] : [];
  });
}

/** Whether a player of the ended room moved to the new game: the final ranking says so beside them. */
export function inRematch(room: Pick<RoomSnapshot, "rematch">, playerId: string): boolean {
  return room.rematch?.players.includes(playerId) ?? false;
}
