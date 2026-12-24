// The game in memory: rooms, seats, rounds, the vote and the end, with the same phases, deadlines,
// events and error codes as apps/game/src/engine.ts. One process holds every room, so there are
// no leases, no compare-and-set and no Redis: a timer per room moves it to its next phase.
import { createHash, randomBytes, randomInt, randomUUID, timingSafeEqual } from "node:crypto";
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
  seededRandom,
  standings,
  voteAccepted,
  voteWaitsFor,
  winners,
} from "./rules.mjs";
import { botAnswers, botCount, newBot, newBots } from "./bots.mjs";
import { suggest as suggestWord, validate } from "./words.mjs";

/** The real game advances a room up to this long after its deadline (its sweeper's grace). */
export const GRACE_MS = 250;
/** How long a vote still waits when only people whose connection dropped are missing (ADR 0193), as in the real game. */
export const VOTE_RETURN_MS = 5_000;

/**
 * The fake's clock when none is given: the wall time the process started at, moved on by a monotonic
 * timer, so a step of the machine's clock can't move it. The Windows runners CI used until December 2026
 * started their jobs with the clock 13-15 s slow and corrected it in one step in the job's first minute
 * (docs/benchmarks/ci-runner-lifecycle.md, finding 6); Node takes the step up at its next resync. On
 * Date.now(), a round running then had its deadline jump into the past, and an answer sent with seconds
 * left on the page was refused as too late (pull request #280; run 48237566951). Deadlines and serverNow
 * come from this one clock, so a page's offset follows it too.
 */
export const steadyNow = () => Math.round(performance.timeOrigin + performance.now());

/** No "did you mean …?" this close to the round's deadline. */
const SUGGEST_BEFORE_DEADLINE_MS = 1000;
const MIN_SUGGEST_LETTERS = 4;

/** Whether an answer can get a "did you mean …?" at all: four Hebrew letters or more. */
export function suggestible(raw) {
  return cleanAnswer(raw).replace(/[^א-ת]/g, "").length >= MIN_SUGGEST_LETTERS;
}
/** An ended room is kept this long for late resumes, then forgotten (the real game's lobby TTL). */
const ENDED_ROOM_MS = 600_000;

const CODE_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789";
export const ROOM_CODE = /^[ABCDEFGHJKMNPQRSTUVWXYZ23456789]{6}$/;

export class GameError extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

const hash = (t) => createHash("sha256").update(t).digest();

function defaultSchedule(fn, ms) {
  const t = setTimeout(fn, ms);
  return () => clearTimeout(t);
}

/**
 * config: { roundSeconds, voteSeconds, resultsSeconds, maxRounds, maxStrikes, seed,
 *           quickplayMinPlayers, quickplayCountdownSeconds }
 * emit(roomCode, event, payload) sends to everyone in the room; now() and schedule(fn, ms) are
 * the clock (steadyNow and setTimeout by default; the tests pass a manual one).
 */
export function createEngine({ categories, config, emit, now = steadyNow, schedule = defaultSchedule }) {
  if (!categories.some((c) => c.letters.length > 0)) throw new Error("no playable category: every letter has fewer than 3 words");
  const byId = new Map(categories.map((c) => [c.id, c]));
  const rooms = new Map();
  const reports = new Set(); // "<room>:<reporter>:<reported>": the reports already logged (ADR 0134)
  const cancels = new Map(); // room code -> cancels its timer
  let openQuickplay = null;
  let closed = false;

  const present = (r) => r.players.filter((p) => !p.left).length;
  const connected = (r) => r.players.filter((p) => !p.left && p.connected).length;
  const withBots = (r) => r.players.some((p) => p.bot === true);
  /** Whether a person (bots never vote) other than the answer's owner can vote on it. */
  const canBeVotedOn = (r, ownerId) => r.players.some((p) => p.bot !== true && !p.left && p.id !== ownerId);
  /** The answers the room votes on: unknown ones, except those no one could vote on (ADR 0127). */
  const toVote = (evaluated) => evaluated.filter((e) => e.verdict === "unknown" && !e.unvoted);

  function snapshot(room) {
    return {
      code: room.code,
      type: room.type,
      phase: room.phase,
      hostId: room.hostId,
      players: room.players.map(({ id, nickname, score, strikes, eliminated, left, connected: c, bot }) => ({
        id,
        nickname,
        score,
        strikes,
        eliminated,
        left,
        connected: c,
        bot: bot === true,
      })),
      round: room.round,
      maxRounds: room.maxRounds,
      letter: room.letter,
      category: room.category,
      deadline: room.deadline,
      serverNow: now(),
      voting:
        room.phase === "voting" && room.pending
          ? toVote(room.pending).map(({ playerId, nickname, answer }) => ({ playerId, nickname, answer }))
          : null,
      lastResults: room.lastResults,
      winners: room.winners,
      notice: room.notice,
      rematch: room.rematch ? { players: Object.keys(room.rematch.moved) } : null,
    };
  }

  const broadcast = (room) => emit(room.code, "room:state", snapshot(room));

  /** The room's timer: its next transition at its deadline (plus the grace), or none. */
  function arm(room) {
    cancels.get(room.code)?.();
    cancels.delete(room.code);
    if (closed) return;
    if (room.phase === "ended") {
      cancels.set(room.code, schedule(() => forget(room.code), ENDED_ROOM_MS));
    } else if (room.deadline !== null) {
      cancels.set(room.code, schedule(() => advance(room.code), Math.max(0, room.deadline - now()) + GRACE_MS));
    }
  }

  function forget(code) {
    cancels.get(code)?.();
    cancels.delete(code);
    rooms.delete(code);
    if (openQuickplay === code) openQuickplay = null;
  }

  function nickname(raw) {
    const nick = cleanNickname(raw);
    if (!nick) throw new GameError("bad_nickname");
    return nick;
  }

  function newPlayer(nick, conn) {
    return { id: randomUUID(), nickname: nick, score: 0, strikes: 0, eliminated: false, left: false, connected: true, conn };
  }

  function newRoom(type, host) {
    let code;
    do {
      code = Array.from({ length: 6 }, () => CODE_ALPHABET[randomInt(CODE_ALPHABET.length)]).join("");
    } while (rooms.has(code));
    const room = {
      code,
      type,
      phase: "lobby",
      hostId: type === "private" ? host.id : null,
      players: [host],
      maxRounds: config.maxRounds,
      round: 0,
      letter: null,
      category: null,
      deadline: null,
      used: [],
      pending: null,
      lastResults: null,
      winners: null,
      notice: null,
      rematch: null, // after the game: { code, moved: old player id -> id in the new room } (ADR 0123)
      // Every room with the same seed plays the same rounds, whatever order rooms are made in.
      rng: seededRandom(config.seed),
      tokens: new Map(), // player id -> sha256 of their resume token
      answers: new Map(), // player id -> answer, this round
      votes: new Map(), // answer owner -> Map(voter -> accept), this round
    };
    rooms.set(code, room);
    return room;
  }

  function issueToken(room, playerId) {
    const t = randomBytes(24).toString("base64url");
    room.tokens.set(playerId, hash(t));
    return t;
  }

  /** Adds a player; in a public room (or when `numbered`) a taken nickname gets a number instead of an error. */
  function addPlayer(room, player, numbered = room.type === "public") {
    if (present(room) >= MAX_PLAYERS) throw new GameError("room_full");
    const taken = new Set(room.players.filter((p) => !p.left).map((p) => p.nickname.toLocaleLowerCase("he")));
    if (taken.has(player.nickname.toLocaleLowerCase("he"))) {
      if (!numbered) throw new GameError("nickname_taken");
      const free = [2, 3, 4, 5, 6, 7, 8, 9].map((n) => `${player.nickname} ${n}`).find((n) => !taken.has(n.toLocaleLowerCase("he")));
      if (!free) throw new GameError("nickname_taken");
      player.nickname = free;
    }
    room.players.push(player);
  }

  /**
   * A public room before its first round: the countdown runs while enough players are connected. Not once
   * bots are in: then round 1 starts at once, whoever is connected.
   */
  function quickplayPhase(room) {
    if (room.type !== "public" || room.round !== 0 || withBots(room)) return;
    const enough = connected(room) >= config.quickplayMinPlayers;
    if (room.phase === "lobby" && enough) {
      const full = present(room) >= MAX_PLAYERS;
      room.phase = "countdown";
      room.deadline = now() + (full ? 0 : config.quickplayCountdownSeconds * 1000);
    } else if (room.phase === "countdown" && !enough) {
      room.phase = "lobby";
      room.deadline = null;
    }
  }

  function changed(room) {
    arm(room);
    broadcast(room);
  }

  function getRoom(code) {
    const room = rooms.get(code);
    if (!room) throw new GameError("not_found");
    return room;
  }

  function startRound(room) {
    const pick = pickRound(categories, new Set(room.used), room.rng);
    const { category, letter } = pick;
    room.phase = "round";
    room.round += 1;
    room.letter = letter;
    room.category = { id: category.id, name: category.name };
    room.deadline = now() + config.roundSeconds * 1000;
    room.used.push(`${category.id}:${letter}`);
    room.pending = null;
    room.notice = null;
    room.answers = new Map();
    room.votes = new Map();
    // The bots answer as the round starts: a word of its list each (nobody sees an answer before the results).
    const bots = room.players.filter((p) => p.bot === true && isActive(p));
    if (bots.length > 0) {
      const words = category.entries.filter((e) => e.key[0] === letter).map((e) => e.word);
      for (const [id, word] of botAnswers(bots, words)) room.answers.set(id, word);
    }
    if (room.round === 1 && room.type === "public" && openQuickplay === room.code) openQuickplay = null;
    emit(room.code, "round:start", { round: room.round, letter, category: room.category, deadline: room.deadline, serverNow: now() });
    changed(room);
  }

  function evaluate(room) {
    const category = byId.get(room.category.id);
    const evaluated = room.players.filter(isActive).map((p) => {
      const answer = cleanAnswer(room.answers.get(p.id) ?? "");
      const base = { playerId: p.id, nickname: p.nickname, answer };
      if (answer === "") return { ...base, verdict: "empty", key: "" };
      const { verdict, reason, key } = validate(category, room.letter, answer);
      // With bots, an unknown answer no person could vote on is rejected at once, without a vote (ADR 0127).
      if (verdict === "unknown" && withBots(room) && !canBeVotedOn(room, p.id)) return { ...base, verdict, key, accepted: false, unvoted: true };
      return { ...base, verdict, ...(reason ? { reason } : {}), key };
    });
    if (toVote(evaluated).length === 0) return finish(room, evaluated);
    room.phase = "voting";
    room.pending = evaluated;
    room.voteEnds = now() + config.voteSeconds * 1000;
    room.deadline = voteDeadline(room, room.voteEnds);
    const items = toVote(evaluated).map(({ playerId, nickname: n, answer }) => ({ playerId, nickname: n, answer }));
    emit(room.code, "vote:start", { round: room.round, items, deadline: room.deadline, serverNow: now() });
    changed(room);
  }

  function finishVote(room) {
    // An answer whose author left is out of the round, even if the leave and the vote's end crossed (ADR 0131).
    const gone = new Set(room.players.filter((p) => p.left).map((p) => p.id));
    const evaluated = (room.pending ?? []).filter((p) => !gone.has(p.playerId)).map((p) => {
      if (p.verdict !== "unknown" || p.unvoted) return p;
      const count = countVotes(room.votes.get(p.playerId)?.values() ?? []);
      return { ...p, accepted: voteAccepted(count), votes: count };
    });
    finish(room, evaluated);
  }

  /**
   * When the running vote ends (ADR 0193): now, once everyone has voted; soon, when only people whose connection
   * dropped are missing; at the end of its time while someone here hasn't voted.
   */
  function voteDeadline(room, deadline) {
    switch (voteWaitsFor(room.players, toVote(room.pending ?? []).map((e) => e.playerId), room.votes)) {
      case "nobody":
        return now();
      case "dropped":
        return Math.min(deadline, now() + VOTE_RETURN_MS);
      default:
        return room.voteEnds;
    }
  }

  /** Moves the vote to the deadline it should have now: after every vote, and when a voter drops, comes back or leaves. */
  function moveVoteDeadline(room) {
    if (room.phase !== "voting" || room.deadline === null || room.deadline <= now()) return;
    const deadline = voteDeadline(room, room.deadline);
    if (deadline === room.deadline) return;
    room.deadline = deadline;
    changed(room);
  }

  function finish(room, evaluated) {
    const nicknames = new Map(evaluated.map((e) => [e.playerId, e.nickname]));
    const scored = scoreRound(evaluated);
    const result = {
      round: room.round,
      letter: room.letter,
      category: room.category,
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
      })),
    };
    room.players = applyScores(room.players, scored, config.maxStrikes);
    // Every round, the last one included, shows its results for resultsSeconds; then the next
    // round or, after the last one, the end (endGame).
    room.pending = null;
    room.lastResults = result;
    room.phase = "results";
    room.deadline = now() + config.resultsSeconds * 1000;
    room.winners = null;
    emit(room.code, "round:results", { ...result, standings: table(room), serverNow: now() });
    changed(room);
  }

  /** After the last round's results: the final ranking, with the winners from the final totals. */
  function endGame(room) {
    room.phase = "ended";
    room.deadline = null;
    room.winners = winners(room.players);
    emit(room.code, "game:end", { winners: room.winners, standings: table(room) });
    changed(room);
  }

  function table(room) {
    return standings(room.players).map(({ id, nickname: n, score, strikes, eliminated, left }) => ({ id, nickname: n, score, strikes, eliminated, left }));
  }

  /** Moves a room whose phase ended to its next phase. */
  function advance(code) {
    cancels.delete(code);
    const room = rooms.get(code);
    if (!room || room.deadline === null) return;
    if (room.deadline > now() - GRACE_MS) return arm(room); // the timer fired early
    switch (room.phase) {
      case "countdown":
        return startRound(room);
      case "results":
        return isGameOver(room.players, room.round, room.maxRounds) ? endGame(room) : startRound(room);
      case "round":
        return evaluate(room);
      case "voting":
        return finishVote(room);
      default:
        room.deadline = null;
    }
  }

  const joined = (room, player, token) => ({ room, player, token, state: snapshot(room) });

  return {
    snapshot,

    createPrivate(rawNickname, conn) {
      const player = newPlayer(nickname(rawNickname), conn);
      const room = newRoom("private", player);
      const token = issueToken(room, player.id);
      arm(room);
      return joined(room, player, token);
    },

    joinPrivate(code, rawNickname, conn) {
      const player = newPlayer(nickname(rawNickname), conn);
      const room = getRoom(code);
      if (room.type !== "private") throw new GameError("not_found");
      if (room.phase !== "lobby") throw new GameError("already_started");
      addPlayer(room, player);
      const token = issueToken(room, player.id);
      broadcast(room);
      return joined(room, player, token);
    },

    /**
     * A new game with the same players, from a room whose game ended (ADR 0123): the first to ask opens a
     * private room and hosts it, the others join it (a taken nickname gets a number). The seat in the
     * ended room stays, disconnected. Asking again gives the same new seat with a new token.
     */
    rematch(code, playerId, conn) {
      const ended = getRoom(code);
      const me = ended.players.find((p) => p.id === playerId);
      // A seat given up from the final ranking stays in it (ADR 0131), but it can't move.
      if (!me || me.left || me.gaveUp) throw new GameError("not_in_room");
      if (ended.phase !== "ended") throw new GameError("not_allowed");
      let next = ended.rematch ? (rooms.get(ended.rematch.code) ?? null) : null;
      const moved = next ? ended.rematch.moved[playerId] : undefined;
      const seat = moved ? next.players.find((p) => p.id === moved && !p.left) : undefined;
      if (seat) {
        seat.connected = true;
        seat.conn = conn;
        const token = issueToken(next, seat.id);
        broadcast(next);
        return joined(next, seat, token);
      }
      // Not moved yet, or that seat is gone (it left the new room's lobby): ask afresh.
      const player = newPlayer(me.nickname, conn);
      if (next) {
        if (next.phase !== "lobby") throw new GameError("already_started");
        addPlayer(next, player, true);
        broadcast(next);
      } else {
        next = newRoom("private", player); // the first, or the room before it emptied: a new one
        // The same bots come along (new ids, same names), so its host can start at once (ADR 0127).
        for (const b of ended.players.filter((p) => p.bot === true)) addPlayer(next, newBot(b.nickname), true);
        arm(next);
      }
      const token = issueToken(next, player.id);
      const before = ended.rematch?.code === next.code ? ended.rematch.moved : {};
      ended.rematch = { code: next.code, moved: { ...before, [playerId]: player.id } };
      me.connected = false;
      me.conn = null;
      changed(ended);
      return joined(next, player, token);
    },

    /** Joins the open public room, or opens a new one. */
    joinQuickplay(rawNickname, conn) {
      const player = newPlayer(nickname(rawNickname), conn);
      const open = openQuickplay ? rooms.get(openQuickplay) : null;
      if (open && open.type === "public" && open.round === 0 && (open.phase === "lobby" || open.phase === "countdown") && present(open) < MAX_PLAYERS) {
        addPlayer(open, player);
        quickplayPhase(open);
        if (present(open) >= MAX_PLAYERS) openQuickplay = null;
        const token = issueToken(open, player.id);
        changed(open);
        return joined(open, player, token);
      }
      const room = newRoom("public", player);
      openQuickplay = room.code;
      const token = issueToken(room, player.id);
      return joined(room, player, token);
    },

    /**
     * Quick play now (ADR 0127): bots fill the public room up to BOT_TABLE players (at least one, at most the
     * free seats), and round 1 starts at once; the room leaves matchmaking. Asking again once they're in
     * changes nothing.
     */
    addBots(code, playerId) {
      const room = rooms.get(code);
      if (!room?.players.some((p) => p.id === playerId && !p.left)) throw new GameError("not_in_room");
      if (room.type !== "public") throw new GameError("not_allowed");
      if (withBots(room)) return;
      if (room.round !== 0 || (room.phase !== "lobby" && room.phase !== "countdown")) throw new GameError("already_started");
      const free = MAX_PLAYERS - present(room);
      if (free <= 0) throw new GameError("not_allowed");
      for (const bot of newBots(botCount(present(room), free), room.players.map((p) => p.nickname))) room.players.push(bot);
      if (openQuickplay === code) openQuickplay = null;
      room.phase = "countdown";
      room.deadline = now(); // round 1 starts right away
      changed(room);
    },

    /** Back into a room after a reconnect: a new token, and the seat's older connection to close. */
    resume(code, playerId, rawToken, conn) {
      const room = rooms.get(code);
      const stored = room?.tokens.get(playerId);
      if (!stored || !timingSafeEqual(stored, hash(rawToken))) throw new GameError("bad_token");
      const player = room.players.find((p) => p.id === playerId);
      if (!player || player.left || player.gaveUp) throw new GameError("not_found");
      const previousConn = player.conn && player.conn !== conn ? player.conn : null;
      player.connected = true;
      player.conn = conn;
      quickplayPhase(room);
      const token = issueToken(room, playerId);
      changed(room);
      moveVoteDeadline(room);
      return { room, token, previousConn, state: snapshot(room) };
    },

    disconnected(code, playerId, conn) {
      const room = rooms.get(code);
      const player = room?.players.find((p) => p.id === playerId && p.conn === conn);
      if (!player) return; // a newer connection already took over
      player.connected = false;
      player.conn = null;
      quickplayPhase(room);
      changed(room);
      moveVoteDeadline(room);
    },

    start(code, playerId) {
      const room = getRoom(code);
      if (room.type !== "private") throw new GameError("not_allowed");
      if (room.hostId !== playerId) throw new GameError("not_host");
      if (room.phase !== "lobby") throw new GameError("already_started");
      if (present(room) < MIN_PRIVATE_PLAYERS) throw new GameError("not_enough_players");
      room.phase = "countdown";
      room.deadline = now(); // round 1 starts right away
      changed(room);
    },

    /** Accepted while the round runs; can be resent until the deadline, and the last one counts. */
    answer(code, playerId, round, raw) {
      const room = getRoom(code);
      if (room.phase !== "round" || room.round !== round) throw new GameError("not_accepting");
      if (room.deadline === null || now() > room.deadline) throw new GameError("too_late");
      const player = room.players.find((p) => p.id === playerId);
      if (!player || player.eliminated || player.left) throw new GameError("not_playing");
      const answer = cleanAnswer(raw);
      room.answers.set(playerId, answer);
      return answer; // as stored: what the player sees locked in (ADR 0122)
    },

    /** The answer this player locked in for the running round, or null (ADR 0122). */
    lockedAnswer(code, playerId) {
      const room = rooms.get(code);
      if (!room || room.phase !== "round") return null;
      const answer = room.answers.get(playerId);
      return answer ? { round: room.round, answer } : null;
    },

    /** "Did you mean …?" for an answer just stored, or null. Never throws. */
    suggest(code, round, raw) {
      if (!suggestible(raw)) return null;
      const answer = cleanAnswer(raw);
      const room = rooms.get(code);
      if (!room || room.phase !== "round" || room.round !== round || !room.category || !room.letter) return null;
      if (room.deadline === null || room.deadline - now() < SUGGEST_BEFORE_DEADLINE_MS) return null;
      return suggestWord(byId.get(room.category.id), room.letter, answer);
    },

    vote(code, voterId, round, ownerId, accept) {
      const room = getRoom(code);
      if (room.phase !== "voting" || room.round !== round) throw new GameError("not_voting");
      if (room.deadline === null || now() > room.deadline) throw new GameError("too_late");
      if (voterId === ownerId) throw new GameError("not_allowed");
      const voter = room.players.find((p) => p.id === voterId);
      if (!voter || voter.left) throw new GameError("not_allowed");
      if (!room.pending?.some((a) => a.playerId === ownerId && a.verdict === "unknown")) throw new GameError("not_found");
      if (!room.votes.has(ownerId)) room.votes.set(ownerId, new Map());
      room.votes.get(ownerId).set(voterId, accept);
      moveVoteDeadline(room);
    },

    /**
     * A report of another player in the room (ADR 0134), with the game's checks: the reporter still holds
     * a seat in it; the reported player is someone else in it, not a bot. Nothing changes in the room. The
     * game writes one log line for it; the fake returns the nicknames, and the server logs that much. The
     * same reporter and reported player again in the room returns null: acknowledged, not logged again.
     */
    report(code, reporterId, reportedId) {
      const room = rooms.get(code);
      const reporter = room?.players.find((p) => p.id === reporterId);
      if (!reporter || reporter.left || reporter.gaveUp) throw new GameError("not_in_room");
      const reported = room.players.find((p) => p.id === reportedId);
      if (!reported || reported.id === reporterId || reported.bot === true) throw new GameError("not_allowed");
      const pair = `${code}:${reporterId}:${reportedId}`;
      if (reports.has(pair)) return null;
      reports.add(pair);
      return { reporter: reporter.nickname, reported: reported.nickname };
    },

    /**
     * The seat is given up for good, its token dropped (ADR 0131). Before the game the player is gone (the
     * host role moves on); during it they're out, keeping their points, ranked last, and nothing waits on
     * them; from the final ranking they stay in it as they finished, only disconnected.
     */
    leave(code, playerId) {
      const room = rooms.get(code);
      const player = room?.players.find((p) => p.id === playerId);
      if (!player || player.left || player.bot === true) return;
      room.tokens.delete(playerId);
      const firstPerson = () => room.players.find((p) => p.bot !== true && !p.left)?.id ?? null;
      if (room.round === 0) {
        room.players = room.players.filter((p) => p.id !== playerId);
        if (room.hostId === playerId) room.hostId = firstPerson();
        quickplayPhase(room);
      } else if (room.phase === "ended") {
        if (player.gaveUp) return;
        player.gaveUp = true;
        player.connected = false;
        player.conn = null;
      } else {
        player.left = true;
        player.connected = false;
        player.conn = null;
        if (room.hostId === playerId) room.hostId = firstPerson();
        if (room.phase === "voting") {
          // Their answer leaves the vote; with nothing left that someone still here can vote on, it ends now.
          room.pending = (room.pending ?? []).filter((e) => e.playerId !== playerId);
          if (!toVote(room.pending).some((e) => canBeVotedOn(room, e.playerId))) room.deadline = Math.min(room.deadline ?? now(), now());
        }
      }
      // No one left to play for: bots don't play alone.
      if (room.players.every((p) => p.left || p.bot === true)) return forget(code);
      // A seat came free in quick play: send players here again, unless another room is open (or bots are in).
      if (room.type === "public" && room.round === 0 && openQuickplay === null && !withBots(room)) openQuickplay = code;
      changed(room);
      moveVoteDeadline(room);
    },

    sync(code) {
      return snapshot(getRoom(code));
    },

    /** Stops every timer (the rooms are dropped with the process). */
    close() {
      closed = true;
      for (const cancel of cancels.values()) cancel();
      cancels.clear();
    },

    /** For tests: a room as the engine holds it. */
    room: (code) => rooms.get(code) ?? null,
  };
}
