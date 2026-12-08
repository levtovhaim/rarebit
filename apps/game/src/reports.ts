// What one connection has reported (ADR 0134): reports are rate-limited per connection, and a player
// is reported once per room. Kept on the socket, so a pod restart or a reconnect starts it over; the
// per-address join limit (ADR 0130) bounds how fast a client gets new connections into rooms.

/** Reports one connection may make within REPORT_WINDOW_MS, across rooms. */
export const MAX_REPORTS = 3;
export const REPORT_WINDOW_MS = 10 * 60_000;

export interface Reports {
  /** The room the reported ids belong to: moving to another room starts the ids over. */
  room: string;
  /** Players this connection reported in that room. */
  ids: string[];
  /** When each report within the window was made, in epoch milliseconds. */
  at: number[];
}

/**
 * Whether a report may go ahead: "new" (check it and log it), "again" (already reported in this room:
 * acknowledged, nothing logged), or "limited" (the connection used its reports for the window). Returns
 * the bookkeeping to keep, pruned to the window and moved to `room`. A "new" one counts against the
 * window at once, whether or not it then passes the room's checks: a refused target costs a report too,
 * so trying ids can't go on without limit.
 */
export function checkReport(
  reports: Reports | undefined,
  room: string,
  target: string,
  now: number,
): { reports: Reports; verdict: "new" | "again" | "limited" } {
  const at = (reports?.at ?? []).filter((t) => now - t < REPORT_WINDOW_MS);
  const ids = reports?.room === room ? reports.ids : [];
  if (ids.includes(target)) return { reports: { room, ids, at }, verdict: "again" };
  if (at.length >= MAX_REPORTS) return { reports: { room, ids, at }, verdict: "limited" };
  return { reports: { room, ids, at: [...at, now] }, verdict: "new" };
}

/** Records a player as reported in `room`, once the report was logged. */
export function recordReport(reports: Reports, room: string, target: string): Reports {
  if (reports.room !== room || reports.ids.includes(target)) return reports;
  return { ...reports, ids: [...reports.ids, target] };
}
