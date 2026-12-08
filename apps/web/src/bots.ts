// Bots (ADR 0127): server-made players that fill a quick-play room's free seats, so one person can play
// a whole game now. The snapshot marks each one (`bot: true`); every list that names a player says so.
import { MAX_PLAYERS, type RoomSnapshot } from "./protocol";

/** Whether the player with this id is a bot: results lines and vote items carry only the id, the players the flag. */
export function isBot(room: Pick<RoomSnapshot, "players">, playerId: string): boolean {
  return room.players.some((p) => p.id === playerId && p.bot === true);
}

/** Whether the lobby offers bots: a quick-play room before its first round, with no bot yet and a free seat. */
export function canAskForBots(room: Pick<RoomSnapshot, "type" | "phase" | "round" | "players">): boolean {
  if (room.type !== "public" || room.round !== 0 || (room.phase !== "lobby" && room.phase !== "countdown")) return false;
  return !room.players.some((p) => p.bot === true) && room.players.filter((p) => !p.left).length < MAX_PLAYERS;
}
