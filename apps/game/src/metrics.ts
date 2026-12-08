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
}

export function createMetrics(gauges: Gauges) {
  const registry = new client.Registry();
  client.collectDefaultMetrics({ register: registry });

  const counter = (name: string, help: string, labelNames: string[] = []) =>
    new client.Counter({ name, help, labelNames, registers: [registry] });
  const histogram = (name: string, help: string, buckets: number[]) =>
    new client.Histogram({ name, help, buckets, registers: [registry] });

  const m = {
    registry,
    roundsTotal: counter("game_rounds_total", "Rounds finished."),
    answersTotal: counter("game_answers_total", "Answers scored, by result.", ["result"]),
    filterBlockedTotal: counter("game_filter_blocked_total", "Nicknames and answers the offensive-word filter blocked.", ["field"]),
    wsDisconnectsTotal: counter("game_ws_disconnects_total", "WebSocket disconnects, by reason.", ["reason"]),
    redisErrorsTotal: counter("game_redis_errors_total", "Redis client errors and failed Redis operations."),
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
      "\"Did you mean …?\" lookups after an answer, by outcome: suggested, none, failed, skipped (the pod's cap).",
      ["outcome"],
    ),
    rematchesTotal: counter(
      "game_rematches_total",
      "Players moved to a new game with the same players, by outcome: opened (the first, who hosts it), joined.",
      ["outcome"],
    ),
    botGamesTotal: counter("game_bot_games_total", "Games started with bots in them (ADR 0127)."),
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
    validationSeconds: histogram("game_validation_seconds", "Validator calls, including the retry.", [
      0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5,
    ]),
    matchmakingWaitSeconds: histogram("game_matchmaking_wait_seconds", "Quick play: from joining to the game starting.", [
      1, 2.5, 5, 10, 15, 30, 60, 120, 300,
    ]),
  };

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
