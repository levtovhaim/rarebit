// What the room snapshot says about where the game is, beyond its phase name.
import type { RoomSnapshot } from "./protocol";

/**
 * Whether the results on screen are the game's last: the final ranking comes next, not another round.
 * The game's own rule (apps/game/src/rules.ts, isGameOver): the last round was played, or at most one
 * player is still in the game (not eliminated, not gone). The server decides; this only names the wait.
 */
export function isFinalResults(room: Pick<RoomSnapshot, "phase" | "round" | "maxRounds" | "players">): boolean {
  if (room.phase !== "results") return false;
  return room.round >= room.maxRounds || room.players.filter((p) => !p.eliminated && !p.left).length <= 1;
}
