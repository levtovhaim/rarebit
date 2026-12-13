// Prometheus metrics on a registry of the server's own. Counts that only Redis knows (active rooms,
// the quick-play queue) are read when Prometheus scrapes.
import client from "@prometheus-io/client";

export interface Gauges {
  roomsActive: () => Promise<{ private: number; public: number }>;
  queueLength: () => Promise<number>;
  playersConnected: () => number;
  draining: () => boolean;
  /** Redis's used_memory and maxmemory (0: no cap), or null when Redis can't be asked. */
  redisMemory?: () => Promise<{ used: number; max: number } | null>;
  /** Rooms whose phase ended more than ROOM_OVERDUE_SECONDS ago and that no pod has advanced. */
  roomsOverdue?: () => Promise<number>;
}

/** How late a room must be to count in game_rooms_overdue. The sweeper looks every 200 ms, so a room this late has been missed, not just not reached yet. */
export const ROOM_OVERDUE_SECONDS = 15;

/**
 * The product analytics' labels (ADR 0141): how a game was played, never who played it. Every value comes
 * from a short fixed list, so each counter has a few dozen series at most:
 *   mode    private (by room code), public (quick play with people), bots (any game with bots in it)
 *   canary  "true" for a game the synthetic canary played, so a dashboard can leave it out; "false" otherwise
 *   round   the round number in two digits, "01" to "10", then "11+" for every later round: as text they sort
 *           in round order, which Grafana and Prometheus go by
 *   outcome how a game ended (GAME_OUTCOMES)
 * No label names a room, a player, a nickname, an answer or an address (test/product-metrics.test.ts).
 */
export const GAME_MODES = ["private", "public", "bots"] as const;
export type GameMode = (typeof GAME_MODES)[number];
export const GAME_OUTCOMES = ["completed", "ended_early", "abandoned"] as const;
export type GameOutcome = (typeof GAME_OUTCOMES)[number];
/** Rounds past this one share a label: MAX_ROUNDS goes up to 30, the default game is 10. */
export const ROUND_LABELS = 10;

/** A round number as the `round` label: "01" … "10", then "11+". */
export function roundLabel(round: number): string {
  return round <= ROUND_LABELS ? String(round).padStart(2, "0") : `${ROUND_LABELS + 1}+`;
}

export function createMetrics(gauges: Gauges) {
  const registry = new client.Registry();
  client.collectDefaultMetrics({ register: registry });

  const counter = (name: string, help: string, labelNames: string[] = []) =>
    new client.Counter({ name, help, labelNames, registers: [registry] });
  const histogram = (name: string, help: string, buckets: number[]) =>
    new client.Histogram({ name, help, buckets, registers: [registry] });
  const gauge = (name: string, help: string) => new client.Gauge({ name, help, registers: [registry] });

  const m = {
    registry,
    roundsTotal: counter("game_rounds_total", "Rounds finished."),
    answersTotal: counter("game_answers_total", "Answers scored, by result.", ["result"]),
    filterBlockedTotal: counter("game_filter_blocked_total", "Nicknames and answers the offensive-word filter blocked.", ["field"]),
    wsDisconnectsTotal: counter("game_ws_disconnects_total", "WebSocket disconnects, by reason.", ["reason"]),
    redisErrorsTotal: counter("game_redis_errors_total", "Redis client errors and failed Redis operations."),
    redisReconnectsTotal: counter(
      "game_redis_reconnects_total",
      "Times this pod replaced its three Redis connections (ADR 0163), by reason: readonly (a write refused by a replica, after a failover), split (the publisher and the subscriber reach different servers), timeout (a connection stopped answering, or hung in its handshake).",
      ["reason"],
    ),
    rateLimitedTotal: counter("game_rate_limited_total", "Client events refused by the per-socket rate limit."),
    connectionsRefusedTotal: counter(
      "game_connections_refused_total",
      "WebSocket connections refused, by reason: not_ready, origin, per_ip, rate_limited (the address's connection limit).",
      ["reason"],
    ),
    addressLimitedTotal: counter(
      "game_address_limited_total",
      "Tries refused by the per-address limits every pod shares (ADR 0130), by limit: connections, joins, rooms.",
      ["limit"],
    ),
    roomsCreatedTotal: counter("game_rooms_created_total", "Rooms opened, by type: private (room:create, a rematch), public (quick play).", ["type"]),
    suggestionsTotal: counter(
      "game_answer_suggestions_total",
      "\"Did you mean …?\" lookups after an answer, by outcome: suggested, none, failed, skipped (the pod's caps, or the validator's circuit open).",
      ["outcome"],
    ),
    // The validator client's limits (ADR 0128).
    validatorInFlight: gauge("game_validator_calls_in_flight", "Calls to the validator in flight from this pod (VALIDATOR_MAX_IN_FLIGHT at most)."),
    validatorQueued: gauge("game_validator_calls_queued", "Calls to the validator waiting for a free slot (VALIDATOR_MAX_QUEUED at most)."),
    validatorRefusedTotal: counter(
      "game_validator_calls_refused_total",
      "Answer checks, word and category lookups this pod didn't send to the validator, by reason: queue_full, queue_timeout (no slot within the call's budget), circuit_open.",
      ["reason"],
    ),
    validatorRetriesTotal: counter(
      "game_validator_retries_total",
      "Calls to the validator tried again, by reason: connection (an error before any answer), status (502, 503 or 504).",
      ["reason"],
    ),
    validatorCircuitOpen: gauge(
      "game_validator_circuit_open",
      "1 while this pod's circuit breaker keeps calls from the validator (open, or half-open with one call trying it); it stays 1 until a call comes after the cool-down.",
    ),
    validatorCircuitOpenedTotal: counter("game_validator_circuit_opened_total", "Times this pod's circuit breaker opened after failed calls in a row."),
    rematchesTotal: counter(
      "game_rematches_total",
      "Players moved to a new game with the same players, by outcome: opened (the first, who hosts it), joined.",
      ["outcome"],
    ),
    leavesTotal: counter(
      "game_leaves_total",
      "Players who gave up their seat, by when (ADR 0131): lobby (before round 1), game (during it), ended (from the final ranking).",
      ["when"],
    ),
    botGamesTotal: counter("game_bot_games_total", "Games started with bots in them (ADR 0127)."),
    // The synthetic canary's games (ADR 0140): counted here only, never with the players' rooms, rounds or answers.
    syntheticRoomsTotal: counter("game_synthetic_rooms_total", "Rooms the synthetic canary opened (game_rooms_created_total counts the players')."),
    syntheticRoundsTotal: counter(
      "game_synthetic_rounds_total",
      "Rounds finished in the synthetic canary's rooms (game_rounds_total counts the players'); their answers stay out of every counter and of the answers stream.",
    ),
    // The product analytics (ADR 0141): counts of games, never of a person.
    gamesStartedTotal: counter(
      "game_games_started_total",
      "Games whose first round began, by mode: private, public (quick play with people), bots; and canary (\"true\" for the synthetic canary's games).",
      ["mode", "canary"],
    ),
    gamesEndedTotal: counter(
      "game_games_ended_total",
      "Games that ended, by mode, canary and outcome: completed (every round played), ended_early (the final ranking came sooner: at most one player still in, or no person in a game with bots), abandoned (the last person left during the game: no ranking).",
      ["mode", "canary", "outcome"],
    ),
    roundsFinishedTotal: counter(
      "game_rounds_finished_total",
      "Rounds finished (the same rounds as game_rounds_total), by mode, canary and round number (01 to 10, then 11+): how far games get.",
      ["mode", "canary", "round"],
    ),
    leavesInRoundTotal: counter(
      "game_leaves_in_round_total",
      "Seats given up during a game (game_leaves_total{when=\"game\"}), by mode, canary and the round the game was in (01 to 10, then 11+).",
      ["mode", "canary", "round"],
    ),
    playerReportsTotal: counter("game_player_reports_total", "Reports of a player that passed the checks and were written to the log (ADR 0134)."),
    votesDiscountedTotal: counter(
      "game_votes_discounted_total",
      "Quick-play votes left out of the count (ADR 0144), by reason: author_address, cast from the address of the answer's author; shared_address, replaced by a later vote from the same address.",
      ["reason"],
    ),
    botAnswersTotal: counter(
      "game_bot_answers_total",
      "Bots' answers scored, by result (game_answers_total counts players' answers only).",
      ["result"],
    ),
    botWordLookupsTotal: counter(
      "game_bot_word_lookups_total",
      "Asking the validator for the bots' words at a round's start, by outcome: ok, failed (the bots answer nothing).",
      ["outcome"],
    ),
    suggestSeconds: histogram("game_answer_suggest_seconds", "\"Did you mean …?\" lookups: reading the room and asking the validator.", [
      0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1,
    ]),
    answerAckSeconds: histogram("game_answer_ack_seconds", "Time from receiving an answer to acknowledging it.", [
      0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1,
    ]),
    validationSeconds: histogram("game_validation_seconds", "Answer checks, including the wait for a slot and the retries.", [
      0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10,
    ]),
    advanceLagSeconds: histogram(
      "game_advance_lag_seconds",
      "How late a room moved to its next phase: from its deadline to the sweeper advancing it (250 ms of grace included).",
      [0.25, 0.5, 1, 2, 5, 10, 15, 30, 60],
    ),
    matchmakingWaitSeconds: histogram("game_matchmaking_wait_seconds", "Quick play: from joining to the game starting.", [
      1, 2.5, 5, 10, 15, 30, 60, 120, 300,
    ]),
  };

  // Both types from the start, so a rate over the counter has a series before the first room opens.
  for (const type of ["private", "public"]) m.roomsCreatedTotal.inc({ type }, 0);
  // The players' games from the start, for the same reason; a canary's appear with its first game.
  for (const mode of GAME_MODES) {
    m.gamesStartedTotal.inc({ mode, canary: "false" }, 0);
    for (const outcome of GAME_OUTCOMES) m.gamesEndedTotal.inc({ mode, canary: "false", outcome }, 0);
  }

  new client.Gauge({
    name: "game_rooms_active",
    help: "Rooms with activity within the room TTL, across all pods.",
    labelNames: ["type"],
    registers: [registry],
    async collect() {
      const counts = await gauges.roomsActive();
      this.set({ type: "private" }, counts.private);
      this.set({ type: "public" }, counts.public);
    },
  });
  new client.Gauge({
    name: "game_rooms_overdue",
    help: `Rooms whose phase ended more than ${ROOM_OVERDUE_SECONDS} s ago and that no pod has advanced, across all pods.`,
    registers: [registry],
    async collect() {
      this.set(gauges.roomsOverdue ? await gauges.roomsOverdue() : 0);
    },
  });
  new client.Gauge({
    name: "game_matchmaking_queue_length",
    help: "Players waiting in the open quick-play room, across all pods.",
    registers: [registry],
    async collect() {
      this.set(await gauges.queueLength());
    },
  });
  new client.Gauge({
    name: "game_players_connected",
    help: "Sockets connected to this pod.",
    registers: [registry],
    collect() {
      this.set(gauges.playersConnected());
    },
  });
  // Redis's memory against its cap, which refuses writes once reached (noeviction, ADR 0130). Every pod
  // reports the same Redis. One INFO per scrape for both gauges; 0 while Redis can't be asked, rather than
  // failing the scrape (a cap of 0 is "no cap", which the alert leaves out).
  let memoryRead: { at: number; value: Promise<{ used: number; max: number } | null> } | null = null;
  const redisMemory = () => {
    const t = Date.now();
    if (!memoryRead || t - memoryRead.at > 1000) {
      memoryRead = { at: t, value: gauges.redisMemory ? gauges.redisMemory().catch(() => null) : Promise.resolve(null) };
    }
    return memoryRead.value;
  };
  new client.Gauge({
    name: "game_redis_memory_used_bytes",
    help: "Redis's used_memory, as INFO memory reports it.",
    registers: [registry],
    async collect() {
      this.set((await redisMemory())?.used ?? 0);
    },
  });
  new client.Gauge({
    name: "game_redis_memory_max_bytes",
    help: "Redis's maxmemory: writes are refused past it (0: no cap).",
    registers: [registry],
    async collect() {
      this.set((await redisMemory())?.max ?? 0);
    },
  });
  new client.Gauge({
    name: "game_draining",
    help: "1 while this pod is shutting down.",
    registers: [registry],
    collect() {
      this.set(gauges.draining() ? 1 : 0);
    },
  });
  return m;
}

export type Metrics = ReturnType<typeof createMetrics>;
