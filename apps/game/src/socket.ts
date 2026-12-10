// Client events (ADR 0020). Every event carries an acknowledgement callback and gets
// { ok: true, ... } or { ok: false, error: "<code>" } back. Payloads are checked with zod, each
// socket has a token-bucket rate limit, and the events that take a seat or open a room count against
// the client address's limits, which every pod shares (ADR 0130).
import type { Server, Socket } from "socket.io";
import { z } from "zod";
import { suggestible, type Engine, type Joined } from "./engine.js";
import { ROOM_CODE } from "./ids.js";
import type { LimitName, Limits } from "./limits.js";
import type { Logger } from "./log.js";
import type { Metrics } from "./metrics.js";
import { snapshot } from "./room.js";
import { GameError } from "./store.js";

const nickname = z.string().max(64);
const roomCode = z
  .string()
  .max(16)
  .transform((s) => s.trim().toUpperCase())
  .pipe(z.string().regex(ROOM_CODE));
const round = z.number().int().min(1).max(100);
const id = z.uuid();

const schemas = {
  "room:create": z.object({ nickname }),
  "room:join": z.object({ roomCode, nickname }),
  "quickplay:join": z.object({ nickname }),
  "quickplay:bots": z.object({}),
  "room:resume": z.object({ roomCode, playerId: id, token: z.string().min(16).max(64) }),
  "game:start": z.object({}),
  "answer:submit": z.object({ round, answer: z.string().max(256) }),
  "vote:cast": z.object({ round, playerId: id, accept: z.boolean() }),
  "room:leave": z.object({}),
  "room:sync": z.object({}),
  "room:rematch": z.object({}),
  "player:report": z.object({ playerId: id }),
} as const;

type EventName = keyof typeof schemas;
type Ack = (reply: Record<string, unknown>) => void;

/**
 * The per-address limits each event counts against (ADR 0130): a seat taken (joins), and a room opened
 * (rooms). quickplay:bots counts as a room: it takes its room out of matchmaking and starts a game there,
 * so the next quickplay:join opens a new one. A rematch opens a room for one of the players at most, after
 * a whole game: a seat only.
 */
const COUNTED: Partial<Record<EventName, LimitName[]>> = {
  "room:create": ["joins", "rooms"],
  "room:join": ["joins"],
  "quickplay:join": ["joins"],
  "room:rematch": ["joins"],
  "quickplay:bots": ["rooms"],
  "player:report": ["reports"],
};

/** The error code a refused event gets back, by the limit it went over; the web UI shows each in Hebrew. */
const REFUSED: Record<LimitName, string> = {
  connections: "too_many_attempts",
  joins: "too_many_joins",
  rooms: "too_many_rooms",
  reports: "too_many_reports",
};

interface SocketData {
  /** The client's address, as the limits count it (set at the handshake, app.ts). */
  address?: string;
  /**
   * The synthetic canary's connection (ADR 0140): its handshake's auth says { synthetic: true }. Its rooms are
   * marked, and its answers stay out of the acknowledgement SLO and of "Did you mean …?". Nothing else differs:
   * the same limits, filter and rules. Any client may say so; it only takes its own games out of the figures.
   */
  synthetic?: boolean;
  roomCode?: string;
  playerId?: string;
  /** "Did you mean …?" in one room's round ("code:round"): lookups made, one in flight, one shown (ADR 0050). */
  suggest?: { key: string; lookups: number; pending: boolean; shown: boolean };
  /** A rematch being asked for on this connection: a second ask waits for it instead of racing it (ADR 0123). */
  rematch?: Promise<Joined>;
  /** Events on this connection whose reply hasn't gone out yet. */
  busy?: number;
  /** server:draining has been sent to this connection (ADR 0149). */
  moved?: boolean;
}

/**
 * The drain's first step (ADR 0149): tells a connection that holds no seat to move to another pod, unless it
 * already was or a reply of its own is still to come (then its event handler tells it after that reply, so the
 * reply reaches it first). It has no room to resume, so moving now costs it nothing, and what it does next
 * happens on a pod that stays. Whether it was told.
 */
function moveIfSeatless(socket: Socket): boolean {
  const data = socket.data as SocketData;
  if (data.roomCode || data.moved || (data.busy ?? 0) > 0) return false;
  data.moved = true;
  socket.emit("server:draining", {});
  return true;
}

/** At the start of a drain: every connection on this pod that holds no seat is told to move. How many were. */
export function moveSeatless(io: Server): number {
  let moved = 0;
  for (const socket of io.of("/").sockets.values()) if (moveIfSeatless(socket)) moved++;
  return moved;
}

/** Per round and connection: at most this many lookups, one at a time, and one suggestion shown. */
const MAX_SUGGEST_LOOKUPS = 3;
/**
 * Per pod: lookups in flight at most. A reconnect resets a connection's counts, so this is the bound
 * a scripted client can't get around; past it, an answer just gets no suggestion.
 */
const MAX_SUGGEST_IN_FLIGHT = 16;

/** Joins and resumes refused for a wrong room code or token before the socket is cut off. */
const MAX_FAILED_JOINS = 5;

/** 10 events in a burst, then 5 a second. */
function bucket(capacity = 10, perSecond = 5) {
  let tokens = capacity;
  let at = Date.now();
  return () => {
    const t = Date.now();
    tokens = Math.min(capacity, tokens + ((t - at) / 1000) * perSecond);
    at = t;
    if (tokens < 1) return false;
    tokens -= 1;
    return true;
  };
}

export function attachSockets(
  io: Server,
  engine: Engine,
  deps: { metrics: Metrics; log: Logger; limits: Limits; draining: () => boolean; now?: () => number },
): void {
  const now = deps.now ?? Date.now;
  let suggestionsInFlight = 0;

  io.on("connection", (socket: Socket) => {
    const data = socket.data as SocketData;
    data.synthetic = (socket.handshake.auth as { synthetic?: unknown } | undefined)?.synthetic === true;
    const take = bucket();
    let failedJoins = 0;

    function bound(): { code: string; playerId: string } {
      if (!data.roomCode || !data.playerId) throw new GameError("not_in_room");
      return { code: data.roomCode, playerId: data.playerId };
    }

    /** Counts guesses at room codes and tokens; the socket is closed after MAX_FAILED_JOINS. */
    async function guarded<T>(work: () => Promise<T>): Promise<T> {
      try {
        return await work();
      } catch (err) {
        if (err instanceof GameError && (err.code === "not_found" || err.code === "bad_token") && ++failedJoins >= MAX_FAILED_JOINS) {
          deps.log.info({ failed_joins: failedJoins }, "too many failed joins; closing the connection");
          setTimeout(() => socket.disconnect(true), 0); // after the reply goes out
        }
        throw err;
      }
    }

    /**
     * One seat per socket: binding to a new seat leaves the one the socket held before, after the
     * new one succeeded (a mistyped room code doesn't cost the old seat). A rematch keeps the old
     * seat in the ended room (`leavePrevious` false): the engine has marked it moved.
     */
    async function bind(code: string, playerId: string, leavePrevious = true) {
      const prev = data.roomCode && data.playerId ? { code: data.roomCode, playerId: data.playerId } : null;
      data.roomCode = code;
      data.playerId = playerId;
      await socket.join(code);
      if (!prev || (prev.code === code && prev.playerId === playerId)) return;
      if (prev.code !== code) await socket.leave(prev.code);
      if (!leavePrevious) return;
      await engine.leave(prev.code, prev.playerId).catch((err: unknown) => {
        deps.metrics.redisErrorsTotal.inc();
        deps.log.warn({ err: String(err), room_id: prev.code }, "couldn't leave the previous seat");
      });
    }

    async function seat(joined: Joined, leavePrevious = true) {
      await bind(joined.room.code, joined.player.id, leavePrevious);
      return { roomCode: joined.room.code, playerId: joined.player.id, token: joined.token, state: snapshot(joined.room, now()) };
    }

    function on<E extends EventName>(event: E, handler: (payload: z.output<(typeof schemas)[E]>) => Promise<Record<string, unknown> | void>) {
      socket.on(event as string, async (payload: unknown, ack: unknown) => {
        if (typeof ack !== "function") return;
        data.busy = (data.busy ?? 0) + 1;
        try {
          await handle(payload, ack as Ack);
        } finally {
          data.busy = (data.busy ?? 1) - 1;
          // While draining, every event is served: what a connection here does is in Redis, and its seat moves
          // with the others at the end of the drain (ADR 0149). One that still holds no seat moves now, after
          // its reply.
          if (deps.draining()) moveIfSeatless(socket);
        }
      });

      async function handle(payload: unknown, reply: Ack): Promise<void> {
        if (!take()) {
          deps.metrics.rateLimitedTotal.inc();
          return reply({ ok: false, error: "rate_limited" });
        }
        const parsed = schemas[event].safeParse(payload ?? {});
        if (!parsed.success) return reply({ ok: false, error: "bad_request" });
        const counted = COUNTED[event];
        if (counted && data.address) {
          const refused = await deps.limits.take(data.address, counted);
          if (refused) {
            deps.metrics.addressLimitedTotal.inc({ limit: refused.limit });
            return reply({ ok: false, error: REFUSED[refused.limit], retryAfterSeconds: Math.ceil(refused.retryAfterMs / 1000) });
          }
        }
        try {
          reply({ ok: true, ...((await handler(parsed.data as z.output<(typeof schemas)[E]>)) ?? {}) });
        } catch (err) {
          if (err instanceof GameError) return reply({ ok: false, error: err.code });
          deps.metrics.redisErrorsTotal.inc();
          deps.log.error({ err: String(err), event, room_id: data.roomCode }, "event failed");
          reply({ ok: false, error: "unavailable" });
        }
      }
    }

    on("room:create", async ({ nickname: nick }) => {
      return seat(await engine.createPrivate(nick, socket.id, data.synthetic === true));
    });

    on("room:join", async ({ roomCode: code, nickname: nick }) => {
      return seat(await guarded(() => engine.joinPrivate(code, nick, socket.id)));
    });

    on("quickplay:join", async ({ nickname: nick }) => {
      // The canary plays private rooms only: in quick play it would sit in the players' games (ADR 0140).
      if (data.synthetic) throw new GameError("not_allowed");
      return seat(await engine.joinQuickplay(nick, socket.id, data.address));
    });

    // Quick play against bots (ADR 0127): bots fill the waiting room's empty seats and the game starts now.
    on("quickplay:bots", async () => {
      const { code, playerId } = bound();
      await engine.addBots(code, playerId);
    });

    on("room:resume", async ({ roomCode: code, playerId, token }) => {
      const resumed = await guarded(() => engine.resume(code, playerId, token, socket.id, data.address));
      await bind(code, playerId);
      // The seat's older connection (another tab, or a socket the pod hasn't noticed is dead) is
      // closed, on whichever pod holds it.
      if (resumed.previousConn) io.in(resumed.previousConn).disconnectSockets(true);
      // The answer locked in before the reload or the drop, so the client shows it again (ADR 0122).
      const myAnswer = await engine.lockedAnswer(resumed.room, playerId);
      return { token: resumed.token, state: snapshot(resumed.room, now()), myAnswer };
    });

    on("game:start", async () => {
      const { code, playerId } = bound();
      await engine.start(code, playerId);
    });

    on("answer:submit", async ({ round: r, answer }) => {
      const { code, playerId } = bound();
      // The SLO is the players' (ADR 0100): the canary's answers aren't in it (ADR 0140).
      const end = data.synthetic ? () => 0 : deps.metrics.answerAckSeconds.startTimer();
      let stored: string;
      try {
        stored = await engine.answer(code, playerId, r, answer);
      } finally {
        end();
      }
      // The answer counts and is acknowledged now. "Did you mean …?" follows as its own event, to
      // this player only, so it never holds or reorders acknowledgements (ADR 0050).
      // For the answer as stored, so the offer names the text the player sees locked in.
      lookUpSuggestion(code, r, stored);
      // The answer as stored: what the player sees locked in (ADR 0122).
      return { answer: stored };
    });

    /** At most once a round per connection, one lookup at a time, and never past the pod's cap. */
    function lookUpSuggestion(code: string, r: number, answer: string): void {
      if (data.synthetic) return; // the canary never reads one, and its lookups would load the validator for nothing
      if (!suggestible(answer)) return; // short or blocked: no lookup, and no lookup spent
      const key = `${code}:${r}`;
      if (data.suggest?.key !== key) data.suggest = { key, lookups: 0, pending: false, shown: false };
      const s = data.suggest;
      if (s.shown || s.pending || s.lookups >= MAX_SUGGEST_LOOKUPS) return;
      if (suggestionsInFlight >= MAX_SUGGEST_IN_FLIGHT) {
        deps.metrics.suggestionsTotal.inc({ outcome: "skipped" });
        return;
      }
      s.lookups++;
      s.pending = true;
      suggestionsInFlight++;
      void engine
        .suggest(code, r, answer)
        .then((suggestion) => {
          if (!suggestion || !socket.connected) return;
          s.shown = true;
          socket.emit("answer:suggest", { round: r, answer, suggestion });
        })
        .finally(() => {
          s.pending = false;
          suggestionsInFlight--;
        });
    }

    on("vote:cast", async ({ round: r, playerId: owner, accept }) => {
      const { code, playerId } = bound();
      await engine.vote(code, playerId, r, owner, accept);
    });

    on("room:leave", async () => {
      const { code, playerId } = bound();
      await engine.leave(code, playerId);
      // A slow store can let a new seat be taken on this socket while the leave was on its way: that one
      // stays bound (ADR 0131).
      if (data.roomCode !== code || data.playerId !== playerId) return;
      delete data.roomCode;
      delete data.playerId;
      await socket.leave(code);
    });

    // A new game with the same players, from the ended room this socket is in (ADR 0123). The reply is a
    // seat in the new room, like room:create's.
    on("room:rematch", async () => {
      const { code, playerId } = bound();
      data.rematch ??= engine.rematch(code, playerId, socket.id).finally(() => {
        data.rematch = undefined;
      });
      const joined = await data.rematch;
      return seat(joined, false);
    });

    // A report of another player in this room (ADR 0134): a log line, once per reporter, reported player and
    // room; a repeat is acknowledged without a second one. Each try counts against the address's report
    // limit (COUNTED), which a reconnect doesn't reset.
    on("player:report", async ({ playerId: target }) => {
      const { code, playerId } = bound();
      await engine.report(code, playerId, target);
    });

    on("room:sync", async () => {
      const { code, playerId } = bound();
      const room = await engine.sync(code);
      return { state: snapshot(room, now()), myAnswer: await engine.lockedAnswer(room, playerId) };
    });

    socket.on("disconnect", (reason: string) => {
      deps.metrics.wsDisconnectsTotal.inc({ reason });
      if (data.roomCode && data.playerId) {
        engine.disconnected(data.roomCode, data.playerId, socket.id).catch((err: unknown) => {
          deps.metrics.redisErrorsTotal.inc();
          deps.log.warn({ err: String(err), room_id: data.roomCode }, "couldn't mark a player disconnected");
        });
      }
    });
  });
}
