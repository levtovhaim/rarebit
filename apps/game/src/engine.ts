// The game itself: joining rooms, and the phase transitions the sweeper drives. Every change goes
// through store.updateRoom, and every transition first checks that the room is still in the state
// it read, so two pods advancing the same room can't both apply it (ADRs 0019, 0021).
import { timingSafeEqual } from "node:crypto";
import { SPARE_WORDS, botAnswers, botCount, isBot, newBots, sameBots } from "./bots.js";
import type { Config } from "./config.js";
import { isBlocked } from "./filter/filter.js";
import { filterCompact } from "./filter/normalize.js";
import { playerId, roomCode, token, tokenHash } from "./ids.js";
import type { Logger } from "./log.js";
import { roundLabel, type GameMode, type Metrics } from "./metrics.js";
import { playersResult, snapshot, type PendingAnswer, type Room, type RoomType, type RoundResult } from "./room.js";
import {
  MAX_PLAYERS,
  MIN_PRIVATE_PLAYERS,
  applyScores,
  cleanAnswer,
  cleanNickname,
  countVotes,
  isActive,
  isGameOver,
  pickRound,
  scoreRound,
  standings,
  voteAccepted,
  voteWaitsFor,
  winners,
  type CategoryInfo,
  type Player,
  type Scored,
  type Votes,
} from "./rules.js";
import { GameError, type AnswerEvent, type Store } from "./store.js";
import type { ValidatorClient } from "./validator.js";

/** Answers can still be landing in Redis when a round's deadline passes: wait this long. */
export const GRACE_MS = 250;
/**
 * How long a vote still waits when only people whose connection dropped are missing (ADR 0193): a page reloaded, or a
 * pod drained, is back within 2 or 3 s; a closed tab isn't coming back.
 */
export const VOTE_RETURN_MS = 5_000;
/** Waiting for the categories to start a round: 2 s, 4 s, 8 s, then every 10 s. */
const retryDelay = (retries: number) => Math.min(2000 * 2 ** retries, 10_000);
/** How often a pod refreshes the categories it shares with the others through Redis. */
const SHARE_CATEGORIES_MS = 60_000;
/** Shorter answers get no "did you mean …?": the validator's own minimum, checked here to skip the call. */
const MIN_SUGGEST_LETTERS = 4;
/** No lookup this close to the deadline: no time left to act on it, and round-close validation is due. */
const SUGGEST_BEFORE_DEADLINE_MS = 1000;
const hebrewLetters = (s: string) => s.replace(/[^א-ת]/g, "").length;
/**
 * Text for an operator to read in a report's log line (ADR 0134): invisible and control characters (a
 * right-to-left override, a zero-width space between letters) written out as \u{…}, so what is shown
 * is what was stored, and a search for the word finds it.
 */
export const visible = (s: string) => s.replace(/[\p{Cf}\p{Cc}]/gu, (c) => `\\u{${c.codePointAt(0)!.toString(16)}}`);

/** Whether an answer can get a "did you mean …?" at all: four Hebrew letters or more, and not blocked. */
export function suggestible(raw: string): boolean {
  const answer = cleanAnswer(raw);
  return hebrewLetters(answer) >= MIN_SUGGEST_LETTERS && !isBlocked(answer, "answer");
}

/**
 * A round's scored answers for the data pipeline (ADR 0148), from the room as its result is written: they go to
 * the stream in the same Redis step. Never a bot's (ADR 0127) or the synthetic canary's (ADR 0140): they'd skew
 * the rarity the pipeline computes. `answer_id` (room, round, player) is unique per answer, since a player id is
 * new for every seat: ingest keeps one row per id, so an entry it reads twice is stored once. `key`, last, is the
 * validator's comparison key the round was scored with (ADR 0169).
 */
export function answerEvents(room: Room, at: number): AnswerEvent[] {
  const result = room.lastResults;
  if (room.synthetic || !result) return [];
  const bots = new Set(room.players.filter(isBot).map((p) => p.id));
  return result.answers
    .filter((line) => !bots.has(line.playerId))
    .map((line) => ({
      answer_id: `${room.code}:${result.round}:${line.playerId}`,
      room: room.code,
      room_type: room.type,
      round: String(result.round),
      category: result.category.id,
      letter: result.letter,
      player: line.playerId,
      answer: line.answer,
      verdict: line.verdict === "unknown" ? (line.final === "valid" ? "accepted" : "rejected") : line.verdict,
      points: String(line.points),
      at: new Date(at).toISOString(),
      // The validator's key the answer was scored with (ADR 0169): ingest stores it as the normalized answer. Never
      // the filter's fallback ("~…", when the validator was down): that's another kind of key, so none.
      key: line.key && !line.key.startsWith("~") ? line.key : "",
    }));
}

export type Emit = (room: string, event: string, payload: unknown) => void;

export interface EngineDeps {
  store: Store;
  validator: ValidatorClient;
  emit: Emit;
  config: Config;
  metrics: Metrics;
  log: Logger;
  now?: () => number;
  rng?: () => number;
}

export interface Joined {
  room: Room;
  player: Player;
  token: string;
}

/** The answer a player has locked in for the round that's running (ADR 0122). */
export interface LockedAnswer {
  round: number;
  answer: string;
}

export interface Resumed {
  room: Room;
  /** A new token: the one used to resume no longer works. */
  token: string;
  /** The socket that held the seat before, if any: it gets disconnected. */
  previousConn: string | null;
}

export function createEngine(d: EngineDeps) {
  const now = d.now ?? Date.now;
  const rng = d.rng ?? Math.random;
  const c = d.config;
  let sharedAt = -Infinity;

  const broadcast = (room: Room) => d.emit(room.code, "room:state", snapshot(room, now()));
  const same = (r: Room, seen: Room) => r.phase === seen.phase && r.round === seen.round && r.deadline === seen.deadline;
  const roomLog = (room: Room) => d.log.child({ room_id: room.code, round: room.round });
  const present = (r: Room) => r.players.filter((p) => !p.left).length;
  const connected = (r: Room) => r.players.filter((p) => !p.left && p.connected).length;
  const hasBots = (r: Room) => r.players.some(isBot);
  /** No human is left in the room: bots alone don't keep it (ADR 0127). */
  const noHumans = (r: Room) => r.players.every((p) => p.left || isBot(p));
  /** The first person still in the room, who takes the host role over: never a bot. */
  const firstHuman = (players: Player[]) => players.find((p) => !p.left && !isBot(p))?.id ?? null;
  /** Whether someone still in the room can vote on this player's answer: a person, not its author (bots never vote). */
  const canVote = (r: Room, author: string) => r.players.some((p) => !isBot(p) && !p.left && p.id !== author);
  /** Whether this player left the game (ADR 0131): their answer is out of the round. */
  const hasLeft = (r: Room, id: string) => r.players.some((p) => p.id === id && p.left);
  /** The product metrics' labels for a game (ADR 0141): how it's played, never who plays it. */
  const gameLabels = (r: Room): { mode: GameMode; canary: string } => ({
    mode: hasBots(r) ? "bots" : r.type,
    canary: r.synthetic === true ? "true" : "false",
  });
  /** When a seat was given up, for game_leaves_total (ADR 0131). */
  const leftWhen = (r: Room) => (r.round === 0 ? "lobby" : r.phase === "ended" ? "ended" : "game");

  /** For work after a room change was written: a failure is logged, and the change stands. */
  async function bestEffort(what: string, code: string, work: Promise<unknown>): Promise<void> {
    try {
      await work;
    } catch (err) {
      d.metrics.redisErrorsTotal.inc();
      d.log.warn({ err: String(err), room_id: code }, `couldn't ${what}`);
    }
  }

  function nickname(raw: string): string {
    const nick = cleanNickname(raw);
    if (!nick) throw new GameError("bad_nickname");
    if (isBlocked(nick, "nickname")) {
      d.metrics.filterBlockedTotal.inc({ field: "nickname" });
      throw new GameError("nickname_blocked");
    }
    return nick;
  }

  function newPlayer(nick: string, conn: string): Player {
    return { id: playerId(), nickname: nick, score: 0, strikes: 0, eliminated: false, left: false, connected: true, joinedAt: now(), conn };
  }

  function newRoom(code: string, type: RoomType, host: Player): Room {
    return {
      code,
      type,
      phase: "lobby",
      hostId: type === "private" ? host.id : null,
      players: [host],
      maxRounds: c.MAX_ROUNDS,
      createdAt: now(),
      startedAt: null,
      round: 0,
      letter: null,
      category: null,
      deadline: null,
      used: [],
      pending: null,
      lastResults: null,
      winners: null,
      notice: null,
      startRetries: 0,
      rematch: null,
      botAnswers: null,
    };
  }

  /**
   * Adds a player; in a public room (or when `numbered`) a taken nickname gets a number instead of an
   * error.
   */
  function addPlayer(room: Room, player: Player, numbered = room.type === "public"): Room {
    if (present(room) >= MAX_PLAYERS) throw new GameError("room_full");
    const taken = new Set(room.players.filter((p) => !p.left).map((p) => p.nickname.toLocaleLowerCase("he")));
    let nick = player.nickname;
    if (taken.has(nick.toLocaleLowerCase("he"))) {
      if (!numbered) throw new GameError("nickname_taken");
      const free = [2, 3, 4, 5, 6, 7, 8, 9].map((n) => `${nick} ${n}`).find((n) => !taken.has(n.toLocaleLowerCase("he")));
      if (!free) throw new GameError("nickname_taken");
      nick = free;
    }
    return { ...room, players: [...room.players, { ...player, nickname: nick }] };
  }

  /**
   * A public room before its first round: the countdown runs while enough players are connected
   * (it starts at once with a full room), and stops when too few are. A room with bots is already
   * starting (ADR 0127): nothing here moves it.
   */
  function quickplayPhase(r: Room): Room {
    if (r.type !== "public" || r.round !== 0 || hasBots(r)) return r;
    const enough = connected(r) >= c.QUICKPLAY_MIN_PLAYERS;
    if (r.phase === "lobby" && enough) {
      const full = present(r) >= MAX_PLAYERS;
      return { ...r, phase: "countdown", deadline: now() + (full ? 0 : c.QUICKPLAY_COUNTDOWN_SECONDS * 1000) };
    }
    if (r.phase === "countdown" && !enough) return { ...r, phase: "lobby", deadline: null };
    return r;
  }

  /**
   * When the vote running in `r` ends, by whom it still waits for (ADR 0193): now, once everyone has voted; soon,
   * when only people whose connection dropped are missing; and at the end of its time while someone here hasn't voted.
   */
  function voteDeadline(r: Room, deadline: number, votes: Votes): number {
    const open = (r.pending ?? []).filter((e) => e.verdict === "unknown" && !hasLeft(r, e.playerId)).map((e) => e.playerId);
    switch (voteWaitsFor(r.players, open, votes)) {
      case "nobody":
        return now();
      case "dropped":
        return Math.min(deadline, now() + VOTE_RETURN_MS);
      case "connected":
        return Math.max(deadline, r.voteEnds ?? 0);
    }
  }

  /**
   * Moves the round's vote to the deadline it should have now: called after every vote, and when a voter drops,
   * comes back or leaves. The votes are read after the caller's own write, so of two last votes on two pods, the
   * later one sees both. The sweeper then finishes the vote, as at any deadline. If this fails, the vote keeps the
   * deadline it had. Returns the room if it changed.
   */
  async function moveVoteDeadline(code: string, round: number): Promise<Room | null> {
    let moved: Room | null = null;
    const move = async () => {
      const votes = await d.store.votes(code, round);
      moved = await d.store.updateRoom(code, (r) => {
        if (r.phase !== "voting" || r.round !== round || r.deadline === null || r.deadline <= now()) return null;
        const deadline = voteDeadline(r, r.deadline, votes);
        return deadline === r.deadline ? null : { ...r, deadline };
      });
      if (moved) broadcast(moved);
    };
    await bestEffort("move the vote's deadline", code, move());
    return moved;
  }

  function joined(room: Room, player: Player, t: string): Joined {
    return { room, player: room.players.find((p) => p.id === player.id) ?? player, token: t };
  }

  /** The validator's categories, or, while it's down, the last list any pod got. */
  async function categories(): Promise<CategoryInfo[]> {
    try {
      const list = await d.validator.categories();
      if (now() - sharedAt > SHARE_CATEGORIES_MS) {
        sharedAt = now();
        void bestEffort("share the categories", "", d.store.setSharedCategories(list));
      }
      return list;
    } catch (err) {
      const shared = await d.store.sharedCategories().catch(() => null);
      if (shared && shared.length > 0) {
        d.log.warn({ err: String(err) }, "categories unavailable, using the list another pod shared");
        return shared;
      }
      throw err;
    }
  }

  /**
   * A private room with its host, and any bots it starts with (a rematch of a game with bots). A synthetic room
   * (the canary's, ADR 0140) isn't counted with the players' rooms.
   */
  async function openPrivate(nick: string, conn: string, bots: Player[] = [], synthetic = false): Promise<Joined> {
    const player = newPlayer(nick, conn);
    const t = token();
    for (let attempt = 0; attempt < 5; attempt++) {
      const fresh = newRoom(roomCode(), "private", player);
      const room: Room = { ...fresh, players: [...fresh.players, ...bots], ...(synthetic ? { synthetic: true as const } : {}) };
      if (await d.store.createRoom(room, player.id, tokenHash(t))) {
        if (synthetic) d.metrics.syntheticRoomsTotal.inc();
        else d.metrics.roomsCreatedTotal.inc({ type: "private" });
        return joined(room, player, t);
      }
    }
    throw new GameError("busy");
  }

  async function joinPrivateRoom(code: string, nick: string, conn: string, numbered: boolean): Promise<Joined> {
    const player = newPlayer(nick, conn);
    const t = token();
    // The token first: a player in the room always has one. A join that fails later leaves an
    // unused entry, which expires with the room.
    if (!(await d.store.setToken(code, player.id, tokenHash(t)))) throw new GameError("not_found");
    const room = await d.store.updateRoom(code, (r) => {
      if (r.type !== "private") throw new GameError("not_found");
      if (r.phase !== "lobby") throw new GameError("already_started");
      return addPlayer(r, player, numbered);
    });
    if (!room) throw new GameError("not_found");
    broadcast(room);
    return joined(room, player, t);
  }

  /** Back into a seat the player already has in another room (a rematch asked for again), with a new token. */
  async function reseat(code: string, id: string, conn: string): Promise<Joined> {
    const t = token();
    if (!(await d.store.setToken(code, id, tokenHash(t)))) throw new GameError("not_found");
    const room = await d.store.updateRoom(code, (r) => {
      const p = r.players.find((x) => x.id === id);
      if (!p || p.left) throw new GameError("not_found");
      return quickplayPhase({ ...r, players: r.players.map((x) => (x.id === id ? { ...x, connected: true, conn } : x)) });
    });
    if (!room) throw new GameError("not_found");
    broadcast(room);
    return joined(room, room.players.find((p) => p.id === id)!, t);
  }

  const engine = {
    /** synthetic: the connection is the canary's (ADR 0140), and so is the room. */
    async createPrivate(rawNickname: string, conn: string, synthetic = false): Promise<Joined> {
      return openPrivate(nickname(rawNickname), conn, [], synthetic);
    },

    async joinPrivate(code: string, rawNickname: string, conn: string): Promise<Joined> {
      return joinPrivateRoom(code, nickname(rawNickname), conn, false);
    },

    /**
     * A new game with the same players, from a room whose game ended (ADR 0123). The first player to
     * ask opens a private room and hosts it; the room's code is written into the ended room in one
     * compare-and-set step, so when players on different pods ask at once, one room wins and the
     * others join it. The player's seat in the ended room stays (disconnected, not left), so the
     * others still see the final ranking with them in it. Asking again (a lost acknowledgement,
     * another tab) gives the same new seat, with a new token.
     */
    async rematch(code: string, id: string, conn: string): Promise<Joined> {
      for (let attempt = 0; attempt < 5; attempt++) {
        const ended = await d.store.getRoom(code);
        if (!ended) throw new GameError("not_found");
        const me = ended.players.find((p) => p.id === id);
        // A seat given up from the final ranking stays in it (ADR 0131), but it can't move.
        if (!me || me.left || me.gaveUp) throw new GameError("not_in_room");
        if (ended.phase !== "ended") throw new GameError("not_allowed");
        const seen = ended.rematch ?? null;
        const already = seen?.moved[id];
        if (seen && already) {
          try {
            return await reseat(seen.code, already, conn);
          } catch (err) {
            if (!(err instanceof GameError) || err.code !== "not_found") throw err;
            // That seat is gone (the player left the new room's lobby, or the room went): ask afresh.
            await d.store.updateRoom(code, (r) => {
              const cur = r.rematch;
              if (!cur || cur.code !== seen.code || cur.moved[id] !== already) return null;
              const { [id]: _gone, ...moved } = cur.moved;
              return { ...r, rematch: { ...cur, moved } };
            });
            continue;
          }
        }

        let seat: Joined;
        if (seen) {
          try {
            // Numbered if taken: the new room is an ordinary private room, and others may have joined it by its code.
            seat = await joinPrivateRoom(seen.code, me.nickname, conn, true);
          } catch (err) {
            if (!(err instanceof GameError) || err.code !== "not_found") throw err; // already_started, room_full: final
            // The new room is gone (everyone left its lobby): forget it, and open another.
            await d.store.updateRoom(code, (r) => (r.rematch?.code === seen.code ? { ...r, rematch: null } : null));
            continue;
          }
        } else {
          // A game with bots gets the same bots (new ids): its host can start the new one at once,
          // with nobody to wait for (ADR 0127).
          seat = await openPrivate(me.nickname, conn, sameBots(ended.players, now()), ended.synthetic === true);
        }

        let recorded = false;
        const written = await d.store.updateRoom(code, (r) => {
          recorded = false;
          const p = r.players.find((x) => x.id === id);
          const current = r.rematch ?? null;
          if (r.phase !== "ended" || !p || p.left || p.gaveUp) return null;
          if (current?.moved[id]) return null; // moved meanwhile, from another tab: that seat counts
          if (current ? current.code !== seat.room.code : seen !== null) return null; // another room won the race
          recorded = true;
          return {
            ...r,
            rematch: { code: seat.room.code, moved: { ...(current?.moved ?? {}), [id]: seat.player.id } },
            players: r.players.map((x) => (x.id === id ? { ...x, connected: false, conn: null } : x)),
          };
        });
        if (recorded && written) {
          d.metrics.rematchesTotal.inc({ outcome: seen ? "joined" : "opened" });
          broadcast(written);
          return seat;
        }
        // Not recorded: the seat is in a room that lost the race, or a second one. Give it back and look again.
        if (seen) await release(seat.room.code, seat.player.id, false);
        else await bestEffort("delete a rematch room that lost the race", seat.room.code, d.store.deleteRoom(seat.room.code));
      }
      throw new GameError("busy");
    },

    /**
     * Joins the open public room, or opens a new one. It starts at 8 players, or after a countdown from
     * QUICKPLAY_MIN_PLAYERS connected.
     */
    async joinQuickplay(rawNickname: string, conn: string): Promise<Joined> {
      const nick = nickname(rawNickname);
      for (let attempt = 0; attempt < 8; attempt++) {
        const open = await d.store.openQuickplayRoom();
        const player = newPlayer(nick, conn);
        const t = token();
        if (open && (await d.store.setToken(open, player.id, tokenHash(t)))) {
          let room: Room | null = null;
          try {
            room = await d.store.updateRoom(open, (r) => {
              // A room with bots is closed to matchmaking: it's starting (ADR 0127).
              if (r.type !== "public" || r.round !== 0 || (r.phase !== "lobby" && r.phase !== "countdown") || hasBots(r)) {
                throw new GameError("closed");
              }
              return quickplayPhase(addPlayer(r, player));
            });
          } catch (err) {
            if (!(err instanceof GameError) || (err.code !== "closed" && err.code !== "room_full")) throw err;
          }
          if (room) {
            if (present(room) >= MAX_PLAYERS) await bestEffort("close quick play", open, d.store.closeQuickplay(open));
            else await bestEffort("keep quick play open", open, d.store.touchOpenQuickplay(open));
            broadcast(room);
            return joined(room, player, t);
          }
        }
        const fresh = newRoom(roomCode(), "public", player);
        if (!(await d.store.createRoom(fresh, player.id, tokenHash(t)))) continue;
        if (!(await d.store.claimOpenQuickplay(open ?? "", fresh.code))) {
          await d.store.deleteRoom(fresh.code); // another pod opened a room first: join that one
          continue;
        }
        d.metrics.roomsCreatedTotal.inc({ type: "public" });
        return joined(fresh, player, t);
      }
      throw new GameError("busy");
    },

    /** Reconnects a player to their room (after a dropped connection or a pod going away). */
    async resume(code: string, id: string, rawToken: string, conn: string): Promise<Resumed> {
      const stored = await d.store.tokenHash(code, id);
      const given = tokenHash(rawToken);
      if (!stored || stored.length !== given.length || !timingSafeEqual(Buffer.from(stored), Buffer.from(given))) {
        throw new GameError("bad_token");
      }
      let previousConn: string | null = null;
      const room = await d.store.updateRoom(code, (r) => {
        const p = r.players.find((x) => x.id === id);
        // A bot has no token, so the check above already refuses it; refused here too (ADR 0127). So is a
        // seat given up (ADR 0131), if this resume read its token before the leave dropped it.
        if (!p || p.left || p.gaveUp || isBot(p)) throw new GameError("not_found");
        previousConn = p.conn && p.conn !== conn ? p.conn : null;
        return quickplayPhase({ ...r, players: r.players.map((x) => (x.id === id ? { ...x, connected: true, conn } : x)) });
      });
      if (!room) throw new GameError("not_found");
      // A new token after the room change: if this write fails, the client gets an error and its
      // old token still works for the retry.
      const t = token();
      if (!(await d.store.setToken(code, id, tokenHash(t)))) throw new GameError("not_found");
      broadcast(room);
      // Back in the middle of a vote: it has its whole time again, if they haven't voted.
      const moved = room.phase === "voting" ? await moveVoteDeadline(code, room.round) : null;
      return { room: moved ?? room, token: t, previousConn };
    },

    async disconnected(code: string, id: string, conn: string): Promise<void> {
      const room = await d.store.updateRoom(code, (r) =>
        r.players.some((p) => p.id === id && p.conn === conn)
          ? quickplayPhase({ ...r, players: r.players.map((p) => (p.id === id ? { ...p, connected: false, conn: null } : p)) })
          : null, // a newer connection already took over
      );
      if (!room) return;
      broadcast(room);
      if (room.phase === "voting") await moveVoteDeadline(code, room.round); // it may have waited only for them
    },

    async start(code: string, id: string): Promise<void> {
      const room = await d.store.updateRoom(code, (r) => {
        if (r.type !== "private") throw new GameError("not_allowed");
        if (r.hostId !== id) throw new GameError("not_host");
        if (r.phase !== "lobby") throw new GameError("already_started");
        if (present(r) < MIN_PRIVATE_PLAYERS) throw new GameError("not_enough_players");
        return { ...r, phase: "countdown", deadline: now() }; // the sweeper starts round 1 right away
      });
      if (!room) throw new GameError("not_found");
      broadcast(room);
    },

    /**
     * Quick play against bots (ADR 0127): bots fill the waiting room's empty seats (up to BOT_TABLE
     * players, at least one bot) and the game starts now. The room leaves matchmaking in the same
     * step: joinQuickplay refuses a room with bots. Asking again once the bots are in does nothing.
     */
    async addBots(code: string, id: string): Promise<void> {
      const room = await d.store.updateRoom(code, (r) => {
        const p = r.players.find((x) => x.id === id);
        if (!p || p.left || isBot(p)) throw new GameError("not_in_room");
        if (r.type !== "public") throw new GameError("not_allowed");
        if (hasBots(r)) {
          // Already filled (a second tap, a resend, another player): nothing to do, even once the game
          // runs. A room with bots in the lobby was put back there by a pod from before bots (it moves
          // a waiting room back without enough people): start it again.
          return r.round === 0 && r.phase === "lobby" ? { ...r, phase: "countdown", deadline: now() } : null;
        }
        if (r.round !== 0 || (r.phase !== "lobby" && r.phase !== "countdown")) throw new GameError("already_started");
        const count = botCount(present(r), MAX_PLAYERS - present(r));
        if (count <= 0) throw new GameError("not_allowed"); // a full room starts by itself
        const players = r.players.filter((x) => !x.left);
        const bots = newBots(count, players.map((x) => x.nickname), now(), rng);
        // The sweeper starts round 1 right away.
        return { ...r, players: [...r.players, ...bots], phase: "countdown", deadline: now() };
      });
      if (!room) {
        if (!(await d.store.getRoom(code))) throw new GameError("not_found");
        return;
      }
      await bestEffort("close quick play", code, d.store.closeQuickplay(code));
      broadcast(room);
    },

    /**
     * Checked and stored in one Redis step, against Redis's clock (store.ts). Returns the answer as
     * stored (trimmed, spaces collapsed, cut to length): the text the player sees locked in (ADR 0122).
     */
    async answer(code: string, id: string, round: number, raw: string): Promise<string> {
      const answer = cleanAnswer(raw);
      const result = await d.store.acceptAnswer(code, round, id, answer);
      if (result !== "ok") throw new GameError(result);
      return answer;
    },

    /**
     * The answer this player has locked in for the room's running round, for a client that reloaded,
     * reconnected or resynced (ADR 0122); null outside a round or before an answer. Never throws: it's
     * read after a resume has already rotated the token, so a failure here must not fail the resume.
     */
    async lockedAnswer(room: Room, id: string): Promise<LockedAnswer | null> {
      if (room.phase !== "round") return null;
      try {
        const answer = (await d.store.answers(room.code, room.round)).get(id);
        return answer ? { round: room.round, answer } : null;
      } catch (err) {
        d.metrics.redisErrorsTotal.inc();
        d.log.warn({ err: String(err), room_id: room.code }, "couldn't read the player's locked answer");
        return null;
      }
    },

    /**
     * A player reports another in the same room (ADR 0134): one structured log line and a count, once per
     * reporter, reported player and room (whichever pod or connection it comes from); the room doesn't
     * change. The reporter must still hold their seat; the reported player must be in the room (one who
     * left can still be reported), not be the reporter and not be a bot. No free text reaches the log:
     * only the room, the two ids and nicknames, and the reported player's answer this round as the game
     * stored it, blocked text included (it stays in the room's answers until they expire), with invisible
     * characters written out. Whether this call logged it: a repeat doesn't.
     */
    async report(code: string, reporterId: string, reportedId: string): Promise<boolean> {
      const room = await d.store.getRoom(code);
      const reporter = room?.players.find((p) => p.id === reporterId);
      if (!room || !reporter || reporter.left || reporter.gaveUp) throw new GameError("not_in_room");
      const reported = room.players.find((p) => p.id === reportedId);
      if (!reported || reported.id === reporter.id || isBot(reported)) throw new GameError("not_allowed");
      const answer = room.round > 0 ? ((await d.store.answers(code, room.round)).get(reported.id) ?? "") : "";
      if (!(await d.store.markReported(room.code, reporter.id, reported.id))) return false;
      d.metrics.playerReportsTotal.inc();
      d.log.info(
        {
          room_id: room.code,
          room_type: room.type,
          round: room.round,
          phase: room.phase,
          reporter_id: reporter.id,
          reporter_nickname: reporter.nickname,
          reported_id: reported.id,
          reported_nickname: reported.nickname,
          reported_answer: visible(answer),
        },
        "player reported",
      );
      return true;
    },

    /**
     * "Did you mean …?" for an answer just stored (ADR 0050): the closest list entry, or null. Only
     * for a suggestible answer, while its round runs with a second or more left, and never a word
     * the filter would block. Never throws: a suggestion is a bonus.
     */
    async suggest(code: string, round: number, raw: string): Promise<string | null> {
      if (!suggestible(raw)) return null;
      const end = d.metrics.suggestSeconds.startTimer();
      try {
        const room = await d.store.getRoom(code);
        if (!room || room.phase !== "round" || room.round !== round || !room.category || !room.letter) return null;
        if (room.deadline === null || room.deadline - now() < SUGGEST_BEFORE_DEADLINE_MS) return null;
        const word = await d.validator.suggest(room.category.id, room.letter, cleanAnswer(raw));
        return word && !isBlocked(cleanAnswer(word), "answer") ? word : null;
      } catch (err) {
        d.metrics.redisErrorsTotal.inc();
        d.metrics.suggestionsTotal.inc({ outcome: "failed" });
        d.log.warn({ err: String(err), room_id: code }, "no suggestion: couldn't read the room");
        return null;
      } finally {
        end();
      }
    },

    async vote(code: string, voterId: string, round: number, ownerId: string, accept: boolean): Promise<void> {
      const result = await d.store.acceptVote(code, round, voterId, ownerId, accept);
      if (result !== "ok") throw new GameError(result);
      await moveVoteDeadline(code, round);
    },

    /**
     * The player gives up their seat for good (ADR 0131): in the lobby, during the game, or from the
     * final ranking. Its token is dropped, so it can't be resumed, and asking again does nothing.
     */
    async leave(code: string, id: string): Promise<void> {
      await release(code, id, true);
    },

    async sync(code: string): Promise<Room> {
      const room = await d.store.getRoom(code);
      if (!room) throw new GameError("not_found");
      return room;
    },

    /** Moves a room whose phase ended to its next phase. Called by the sweeper, under the room's lease. */
    async advance(code: string): Promise<void> {
      const room = await d.store.getRoom(code);
      if (!room || room.deadline === null || room.deadline > now() - GRACE_MS) return;
      d.metrics.advanceLagSeconds.observe((now() - room.deadline) / 1000);
      switch (room.phase) {
        case "countdown":
          return startRound(room);
        case "results":
          // The last round's results get their pause like every other round's; then the end.
          return isGameOver(room.players, room.round, room.maxRounds) ? endGame(room) : startRound(room);
        case "round":
          return evaluate(room);
        case "voting":
          return finishVote(room);
        default:
          // lobby and ended have no deadline; drop a stray one
          await d.store.updateRoom(code, (r) => (same(r, room) ? { ...r, deadline: null } : null));
      }
    },
  };

  /**
   * Gives up a seat (ADR 0131); `counted` for a player's own leave (game_leaves_total), not the engine's.
   *   - Before the game: the player is gone from the room, and the host role moves on (never to a bot).
   *   - During it: out of the game, keeping the points won so far, but not a winner (rules.ts), and
   *     nothing waits on them: their answer in a running round or vote no longer counts, and a vote
   *     left with nothing anyone here can vote on ends now. A private room's host role moves on.
   *   - From the final ranking: still in it as they finished, only disconnected, and marked given up:
   *     no resume or rematch can take it back.
   * Bots alone don't keep a room: the last human out ends it, and it's deleted (ADR 0127).
   */
  async function release(code: string, id: string, counted: boolean): Promise<void> {
    let empty = false;
    let found = false;
    const room = await d.store.updateRoom(code, (r) => {
      const p = r.players.find((x) => x.id === id);
      found = p !== undefined && !isBot(p);
      if (!p || p.left || isBot(p)) return null;
      let next: Room;
      if (r.round === 0) {
        const players = r.players.filter((x) => x.id !== id);
        next = quickplayPhase({ ...r, players, hostId: r.hostId === id ? firstHuman(players) : r.hostId });
      } else if (r.phase === "ended") {
        // Asked again (a resend, another tab): already given up.
        if (p.gaveUp) return null;
        // Marked here, in the room's one write, so a resume or a rematch racing this leave (another tab)
        // is refused by its own write, whatever the order of the token's deletion and its new token.
        next = { ...r, players: r.players.map((x) => (x.id === id ? { ...x, gaveUp: true, connected: false, conn: null } : x)) };
      } else {
        const players = r.players.map((x) => (x.id === id ? { ...x, left: true, connected: false, conn: null } : x));
        next = { ...r, players, hostId: r.hostId === id ? firstHuman(players) : r.hostId };
        if (r.phase === "voting") {
          const pending = (r.pending ?? []).filter((e) => e.playerId !== id);
          const open = pending.some((e) => e.verdict === "unknown" && canVote(next, e.playerId));
          // Nothing left that anyone here can vote on: the sweeper finishes the vote now.
          next = { ...next, pending, deadline: open ? r.deadline : Math.min(r.deadline ?? now(), now()) };
        }
      }
      // Bots alone don't keep a room: the last human out ends it.
      empty = noHumans(next);
      return next;
    });
    // The seat's token goes too, so a resume is refused before it reaches the room. After the room change:
    // a failure here leaves the seat given up all the same (the room's write refuses it), and asking again
    // deletes it then.
    if (found) await bestEffort("drop a token", code, d.store.deleteToken(code, id));
    if (!room) return;
    const when = leftWhen(room);
    if (counted) d.metrics.leavesTotal.inc({ when });
    if (counted && when === "game") d.metrics.leavesInRoundTotal.inc({ ...gameLabels(room), round: roundLabel(room.round) });
    // The last person out of a game in progress: it ends with no ranking (ADR 0141).
    if (empty && when === "game") d.metrics.gamesEndedTotal.inc({ ...gameLabels(room), outcome: "abandoned" });
    if (when === "game") roomLog(room).info({ empty }, "a player left the game");
    if (empty) {
      await bestEffort("delete an empty room", code, d.store.deleteRoom(code));
      if (room.type === "public") await bestEffort("close quick play", code, d.store.closeQuickplay(code));
      return;
    }
    if (room.type === "public" && room.round === 0 && !hasBots(room)) {
      // A seat came free: send quick play here again, unless another room is open by now.
      await bestEffort("reopen quick play", code, d.store.claimOpenQuickplay("", code));
    }
    broadcast(room);
    if (room.phase === "voting") await moveVoteDeadline(code, room.round); // it may have waited only for them
  }

  async function startRound(seen: Room): Promise<void> {
    // Bots don't play alone (ADR 0127). New pods delete a room once its last person leaves, but a room
    // can still get here with bots only (a failed delete, or a pod from before bots): end it.
    if (hasBots(seen) && !seen.players.some((p) => !isBot(p) && isActive(p))) return endGame(seen);
    let pick: ReturnType<typeof pickRound> = null;
    try {
      pick = pickRound(await categories(), new Set(seen.used), rng);
    } catch (err) {
      roomLog(seen).warn({ err: String(err), retries: seen.startRetries }, "no categories from the validator; trying again");
    }
    if (!pick) {
      const waiting = await d.store.updateRoom(seen.code, (r) =>
        same(r, seen)
          ? { ...r, deadline: now() + retryDelay(r.startRetries), startRetries: r.startRetries + 1, notice: "waiting_for_categories" }
          : null,
      );
      if (waiting) broadcast(waiting);
      return;
    }
    const { category, letter } = pick;
    // The bots' answers, decided now and written with the round (ADR 0127): whichever pod evaluates
    // it scores them. A word the filter would block never becomes a bot's answer. With no person
    // connected (a closed tab), there's no lookup: the bots sit the round out, excused, and the
    // absent player's empty answers end the game within MAX_STRIKES rounds.
    const bots = seen.players.filter((p) => isBot(p) && isActive(p));
    let planned: Record<string, string> | null = null;
    if (bots.length > 0) {
      const watched = seen.players.some((p) => !isBot(p) && isActive(p) && p.connected);
      const words = watched ? await d.validator.words(category.id, letter, bots.length + SPARE_WORDS) : [];
      planned = botAnswers(bots, words.filter((w) => !isBlocked(cleanAnswer(w), "answer")), rng);
    }
    const round = seen.round + 1;
    const deadline = now() + c.ROUND_SECONDS * 1000;
    const room = await d.store.updateRoom(seen.code, (r) =>
      same(r, seen)
        ? {
            ...r,
            phase: "round",
            round,
            letter,
            category: { id: category.id, name: category.name },
            deadline,
            used: [...r.used, `${category.id}:${letter}`],
            startedAt: r.startedAt ?? now(),
            pending: null,
            notice: null,
            startRetries: 0,
            botAnswers: planned ? { round, answers: planned } : null,
          }
        : null,
    );
    if (!room) return;
    if (room.round === 1 && hasBots(room)) d.metrics.botGamesTotal.inc();
    if (room.round === 1) d.metrics.gamesStartedTotal.inc(gameLabels(room));
    if (room.round === 1 && room.type === "public") {
      await bestEffort("close quick play", room.code, d.store.closeQuickplay(room.code));
      for (const p of room.players) if (!isBot(p)) d.metrics.matchmakingWaitSeconds.observe((now() - p.joinedAt) / 1000);
    }
    d.emit(room.code, "round:start", { round: room.round, letter, category: room.category, deadline, serverNow: now() });
    broadcast(room);
  }

  async function evaluate(seen: Room): Promise<void> {
    const answers = await d.store.answers(seen.code, seen.round);
    const category = seen.category!;
    const letter = seen.letter!;
    const planned = seen.botAnswers?.round === seen.round ? seen.botAnswers.answers : {};
    const evaluated: PendingAnswer[] = await Promise.all(
      seen.players.filter(isActive).map(async (p): Promise<PendingAnswer> => {
        // A bot's answer was written with the round (ADR 0127); a player's, through answer:submit.
        // A bot with no entry had no word to give (the lookup failed, the list ran short, or its
        // planned answers are another round's): excused, no strike.
        const unplanned = isBot(p) && planned[p.id] === undefined;
        const answer = cleanAnswer((isBot(p) ? planned[p.id] : answers.get(p.id)) ?? "");
        const base = { playerId: p.id, nickname: p.nickname, answer };
        if (unplanned) return { ...base, verdict: "empty", key: "", excused: true };
        if (answer === "") return { ...base, verdict: "empty", key: "" };
        // A blocked answer's text never reaches the other players, the results or the stream.
        if (isBlocked(answer, "answer")) return { ...base, answer: "", verdict: "blocked", key: "" };
        const check = await d.validator.validate(category.id, letter, answer);
        // Without the validator's key, group identical answers by the filter's coarser form.
        const key = check.key || `~${filterCompact(answer)}`;
        if (check.result === "unavailable") return { ...base, verdict: "unknown", key, unchecked: true };
        return { ...base, verdict: check.result, ...(check.reason ? { reason: check.reason } : {}), key };
      }),
    );
    const open = evaluated.filter((e) => e.verdict === "unknown");
    if (open.length === 0) return finish(seen, evaluated);
    // Bots never vote, and nothing waits on them (ADR 0127): in a game with bots, when no human but
    // its author could vote on any unknown answer, there's no vote. They're rejected, as an answer
    // nobody voted for is; but one the validator couldn't check (it was down) costs no strike: the
    // vote that covers an outage in other rooms can't happen here.
    if (hasBots(seen) && !open.some((e) => canVote(seen, e.playerId))) {
      return finish(
        seen,
        evaluated.map((e) => (e.verdict === "unknown" ? { ...e, accepted: false, excused: e.unchecked === true } : e)),
      );
    }
    const room = await d.store.updateRoom(seen.code, (r) => {
      if (!same(r, seen)) return null;
      // A leave can land after the round was read (ADR 0131): the leaver's answer stays out of the vote,
      // and a vote that nobody still here can vote on ends at once, as when the leave lands in the vote.
      const voteEnds = now() + c.VOTE_SECONDS * 1000;
      const voting: Room = { ...r, phase: "voting", pending: evaluated.filter((e) => !hasLeft(r, e.playerId)), voteEnds };
      return { ...voting, deadline: voteDeadline(voting, voteEnds, new Map()) };
    });
    if (!room) return;
    const items = room
      .pending!.filter((e) => e.verdict === "unknown")
      .map(({ playerId, nickname, answer }) => ({ playerId, nickname, answer }));
    d.emit(room.code, "vote:start", { round: room.round, items, deadline: room.deadline, serverNow: now() });
    broadcast(room);
  }

  async function finishVote(seen: Room): Promise<void> {
    const votes = await d.store.votes(seen.code, seen.round);
    // Votes cast count, by whoever cast them. An answer that got none and that nobody still here could vote
    // on (the others left, ADR 0131) is rejected, as one nobody voted for is; but one the validator couldn't
    // check costs no strike, as in a game with bots (ADR 0127). A leaver's own answer is taken out by
    // finish(), against the room it writes.
    const evaluated = (seen.pending ?? []).map((p) => {
      if (p.verdict !== "unknown") return p;
      const count = countVotes(votes.get(p.playerId)?.values() ?? []);
      const excused = count.yes + count.no === 0 && !canVote(seen, p.playerId) && p.unchecked === true;
      return { ...p, accepted: voteAccepted(count), votes: count, ...(excused ? { excused } : {}) };
    });
    return finish(seen, evaluated);
  }

  async function finish(seen: Room, evaluated: PendingAnswer[]): Promise<void> {
    const nicknames = new Map(evaluated.map((e) => [e.playerId, e.nickname]));
    let scored: Scored[] = [];
    // Every round, the last one included, shows its results for RESULTS_SECONDS (ADR 0121); the
    // sweeper then starts the next round or, after the last one, ends the game (endGame).
    // The round's answer events go to the stream in the same Redis step as its result (ADR 0148).
    const room = await d.store.updateRoom(seen.code, (r) => {
      if (!same(r, seen)) return null;
      // Scored against the room written, not the one read: a leave that landed in between takes the
      // leaver's answer out of the round (ADR 0131), so it shares no points and shows no line.
      scored = scoreRound(evaluated.filter((e) => !hasLeft(r, e.playerId)));
      const result: RoundResult = {
        round: seen.round,
        letter: seen.letter!,
        category: seen.category!,
        answers: scored.map((s) => ({
          playerId: s.playerId,
          nickname: nicknames.get(s.playerId) ?? "",
          answer: s.answer,
          verdict: s.verdict,
          ...(s.reason ? { reason: s.reason } : {}),
          final: s.final,
          points: s.points,
          strike: s.strike,
          ...(s.votes ? { votes: s.votes } : {}),
          key: s.key,
        })),
      };
      return {
        ...r,
        players: applyScores(r.players, scored, c.MAX_STRIKES),
        pending: null,
        lastResults: result,
        phase: "results",
        deadline: now() + c.RESULTS_SECONDS * 1000,
        voteEnds: null,
        winners: null,
        botAnswers: null,
      };
    }, (next) => answerEvents(next, now()));
    if (!room) return;
    const result = room.lastResults!;

    // The canary's rounds (ADR 0140) have a counter of their own, and nothing else: their answers would skew
    // the players' figures.
    if (room.synthetic) d.metrics.syntheticRoundsTotal.inc();
    else count(room, scored);
    d.emit(room.code, "round:results", { ...playersResult(result), standings: table(room), serverNow: now() });
    broadcast(room);
  }

  /** A players' round, once its result is written: its counters. */
  function count(room: Room, scored: Scored[]): void {
    // Counted once, after the round's result is written. Bots' answers have counters of their own
    // (ADR 0127), so the players' figures and dashboards aren't skewed by them.
    const bots = new Set(room.players.filter(isBot).map((p) => p.id));
    d.metrics.roundsTotal.inc();
    d.metrics.roundsFinishedTotal.inc({ ...gameLabels(room), round: roundLabel(room.round) });
    for (const s of scored) {
      const label = s.verdict === "unknown" ? (s.accepted ? "accepted" : "rejected") : s.verdict;
      if (bots.has(s.playerId)) {
        d.metrics.botAnswersTotal.inc({ result: label });
        continue;
      }
      d.metrics.answersTotal.inc({ result: label });
      if (s.verdict === "blocked") d.metrics.filterBlockedTotal.inc({ field: "answer" });
    }
  }

  /** After the last round's results: the final ranking. Winners are decided here, from the final totals. */
  async function endGame(seen: Room): Promise<void> {
    const room = await d.store.updateRoom(seen.code, (r) =>
      same(r, seen) ? { ...r, phase: "ended", deadline: null, winners: winners(r.players) } : null,
    );
    if (!room) return;
    // A game that never began (a room of bots alone before round 1) isn't one that ended.
    if (room.round > 0) {
      d.metrics.gamesEndedTotal.inc({ ...gameLabels(room), outcome: room.round >= room.maxRounds ? "completed" : "ended_early" });
    }
    d.emit(room.code, "game:end", { winners: room.winners, standings: table(room) });
    roomLog(room).info({ winners: room.winners }, "game ended");
    broadcast(room);
  }

  function table(room: Room) {
    return standings(room.players).map(({ id, nickname, score, strikes, eliminated, left }) => ({ id, nickname, score, strikes, eliminated, left }));
  }

  return engine;
}

export type Engine = ReturnType<typeof createEngine>;
