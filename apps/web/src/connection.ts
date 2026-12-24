// The browser's connection to the game, behaving as ADR 0020 requires of every client:
//   - WebSocket only, to this page's origin, at this page's path prefix;
//   - after a dropped connection or server:draining: a random 0–2 s wait, then reconnect and
//     room:resume with the newest token (each resume returns a new one);
//   - room:sync when a deadline has passed by 1.5 s with no new state (a lost push).
// A phone that wakes up reconnects at once. Only idempotent actions (answers, votes) are resent, and an
// action whose connection drops before its reply is resent as soon as the next one is back.
import { io, type Socket } from "socket.io-client";
import { lockedAnswer, type Reply, type RoomSnapshot } from "./protocol";
import type { Action, Seat } from "./store";

const ACK_TIMEOUT_MS = 6000;
/**
 * Handshakes the game refuses with a reason the player can act on (too many from this network, ADR 0130):
 * shown while the connection keeps trying, and cleared once it's back.
 */
const REFUSALS = new Set(["too_many_attempts", "too_many_connections"]);
const WATCHDOG_LATE_MS = 1500;
const WATCHDOG_REPEAT_MS = 3000;
/** How long leaving waits for the game to take it (through a reconnect, if one is under way) before going home anyway. */
const LEAVE_WAIT_MS = 5000;

const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

export interface ConnectionOptions {
  /** The game's Socket.IO path, e.g. /socket.io or /pr-12/socket.io. */
  path: string;
  dispatch: (action: Action) => void;
  /** Called whenever the seat changes (to keep it in storage), null when it's gone. */
  onSeat: (seat: Seat | null) => void;
}

export class GameConnection {
  private socket: Socket | null = null;
  private seat: Seat | null = null;
  private room: RoomSnapshot | null = null;
  private offset = 0;
  private closed = false;
  private reconnecting: Promise<void> | null = null;
  private wakeUp: (() => void) | null = null;
  private lastSyncAt = 0;
  /**
   * What fails each send still waiting for its reply. They all went out on `this.socket`: drop() fails
   * them, and empties this, whenever the socket changes.
   */
  private readonly waiting = new Set<(err: Error) => void>();
  private readonly watchdog: ReturnType<typeof setInterval>;
  private readonly onVisible = () => {
    if (document.visibilityState === "visible") this.wakeUp?.();
  };

  constructor(private readonly o: ConnectionOptions) {
    this.watchdog = setInterval(() => void this.checkWatchdog(), 500);
    document.addEventListener("visibilitychange", this.onVisible);
  }

  /** Connects; with a saved seat, goes straight back into its room. */
  async start(seat: Seat | null): Promise<void> {
    this.seat = seat;
    this.o.dispatch({ type: "connecting" });
    await this.reconnect(seat ? "dropped" : null, false);
  }

  close(): void {
    this.closed = true;
    clearInterval(this.watchdog);
    document.removeEventListener("visibilitychange", this.onVisible);
    this.drop();
  }

  async create(nickname: string): Promise<void> {
    await this.takeSeat(await this.call("room:create", { nickname }, false), nickname);
  }

  async join(roomCode: string, nickname: string): Promise<void> {
    await this.takeSeat(await this.call("room:join", { roomCode, nickname }, false), nickname);
  }

  async quickplay(nickname: string): Promise<void> {
    await this.takeSeat(await this.call("quickplay:join", { nickname }, false), nickname);
  }

  /**
   * A new game with the same players (ADR 0123). The reply is a seat in the new room, like room:create's;
   * the game holds one seat per player, so asking again (after a dropped connection) gives the same one.
   */
  async rematch(): Promise<void> {
    const nickname = this.seat?.nickname ?? "";
    const reply = await this.call("room:rematch", {}, true);
    // The new room may have numbered the nickname (someone else took it there): keep the one it shows.
    const shown = reply.ok ? (reply.state as RoomSnapshot).players.find((p) => p.id === reply.playerId)?.nickname : undefined;
    await this.takeSeat(reply, shown ?? nickname);
  }

  async startGame(): Promise<void> {
    const reply = await this.call("game:start", {}, false);
    if (!reply.ok) this.o.dispatch({ type: "error", code: String(reply.error) });
  }

  /** Quick play now (ADR 0127): bots take the room's free seats and round 1 starts; the room:state that follows shows them. */
  async playBots(): Promise<void> {
    const reply = await this.call("quickplay:bots", {}, false);
    if (!reply.ok) this.o.dispatch({ type: "error", code: String(reply.error) });
  }

  async answer(round: number, text: string): Promise<boolean> {
    const reply = await this.call("answer:submit", { round, answer: text }, true);
    // The game replies with the answer as it stored it (trimmed, cut to length): that's what's shown
    // as locked in. A game from before ADR 0122 doesn't send it: then it's the text sent.
    const stored = typeof reply.answer === "string" && reply.answer !== "" ? reply.answer : text;
    if (reply.ok) this.o.dispatch({ type: "answered", round, text: stored });
    else this.o.dispatch({ type: "error", code: String(reply.error) });
    return reply.ok;
  }

  /** "No, keep mine": the answer already sent stays. */
  dismissSuggestion(): void {
    this.o.dispatch({ type: "dismissSuggestion" });
  }

  async vote(round: number, owner: string, accept: boolean): Promise<void> {
    const reply = await this.call("vote:cast", { round, playerId: owner, accept }, true);
    if (reply.ok) this.o.dispatch({ type: "voted", round, owner, accept });
    // not_found: its author left, and the answer left the vote with them (ADR 0131); the next room:state
    // drops it from the screen. Nothing to tell the voter. too_late: the vote just ended (with one voter, on their
    // first tap); that code's own text is about a round's answer.
    else if (reply.error !== "not_found") this.o.dispatch({ type: "error", code: reply.error === "too_late" ? "not_voting" : String(reply.error) });
  }

  /** Mutes or unmutes a player on this phone only, until the room ends (ADR 0134): the game isn't told. */
  mute(playerId: string, muted: boolean): void {
    this.o.dispatch({ type: "muted", playerId, muted });
  }

  /**
   * Reports a player in this room to the game, which logs it (ADR 0134). Safe to send again: the game
   * acknowledges a player reported before in the same room without a second report. Whether it went.
   */
  async report(playerId: string): Promise<boolean> {
    const reply = await this.call("player:report", { playerId }, true);
    if (reply.ok) this.o.dispatch({ type: "reported", playerId });
    else this.o.dispatch({ type: "error", code: String(reply.error) });
    return reply.ok === true;
  }

  /**
   * Leaves the room for good (ADR 0131), or forgets a room we can't get back to. The game is told, and
   * sent it again if the reply is lost; while a reconnect is under way it's sent once the seat is back,
   * so the seat doesn't stay in the game to collect strikes. After LEAVE_WAIT_MS it goes home anyway.
   * Unless the game said yes, this connection is dropped then and a new one opened, holding no seat: the
   * seat is a disconnected one, as after closing the tab, and nothing still on its way on the old
   * connection (a late reply, a slow leave) can touch a seat taken next.
   */
  async leave(): Promise<void> {
    const seat = this.seat;
    let done = seat === null;
    if (seat && (this.socket?.connected || this.reconnecting)) {
      let timer: ReturnType<typeof setTimeout> | undefined;
      const wait = new Promise<false>((r) => (timer = setTimeout(() => r(false), LEAVE_WAIT_MS)));
      done = await Promise.race([this.sendLeave(seat), wait]);
      clearTimeout(timer);
    }
    this.setSeat(null);
    this.room = null;
    this.o.dispatch({ type: "left" });
    if (!done && !this.closed) {
      if (this.reconnecting) return; // it opens a connection with no seat in it (doReconnect)
      void this.reconnect(null, false);
    }
  }

  /**
   * room:leave, sent again once if its reply is lost, as call() does, but only while `seat` is still ours:
   * after leave() went home, a resend could reach a seat taken since. True when the game took it.
   */
  private async sendLeave(seat: Seat): Promise<boolean> {
    const ours = () => this.seat?.roomCode === seat.roomCode && this.seat.playerId === seat.playerId;
    for (let attempt = 1; attempt <= 2; attempt++) {
      if (this.reconnecting) await this.reconnecting;
      if (!ours()) return false;
      try {
        const reply = await this.emit("room:leave", {});
        // not_in_room: this connection holds no seat (it was already given up): nothing to drop.
        return reply.ok || reply.error === "not_in_room";
      } catch {
        await sleep(300);
      }
    }
    return false;
  }

  // ---- internals ---------------------------------------------------------------------------

  private setSeat(seat: Seat | null): void {
    this.seat = seat;
    this.o.onSeat(seat);
  }

  private async takeSeat(reply: Reply, nickname: string): Promise<void> {
    if (!reply.ok) {
      this.o.dispatch({ type: "error", code: String(reply.error) });
      return;
    }
    const seat: Seat = { roomCode: String(reply.roomCode), playerId: String(reply.playerId), token: String(reply.token), nickname };
    this.setSeat(seat);
    this.onState(reply.state as RoomSnapshot, true, seat);
  }

  /** After the state it came with: the answer the game holds for this round shows as locked in again. */
  private restoreAnswer(value: unknown): void {
    const mine = lockedAnswer(value);
    if (mine) this.o.dispatch({ type: "restored", round: mine.round, text: mine.answer });
  }

  private onState(room: RoomSnapshot, seated = false, seat = this.seat): void {
    this.room = room;
    this.offset = room.serverNow - Date.now();
    if (seated && seat) this.o.dispatch({ type: "seated", seat, room, receivedAt: Date.now() });
    else this.o.dispatch({ type: "state", room, receivedAt: Date.now() });
  }

  private open(): Promise<Socket> {
    return new Promise((resolve, reject) => {
      const socket = io({ path: this.o.path, transports: ["websocket"], reconnection: false, timeout: 8000 });
      socket.once("connect_error", (err) => {
        socket.removeAllListeners();
        socket.disconnect();
        reject(err);
      });
      socket.once("connect", () => {
        socket.removeAllListeners("connect_error");
        // Only for a seat: after leaving, the room's broadcasts can still arrive for a moment.
        socket.on("room:state", (room: RoomSnapshot) => {
          if (this.seat) this.onState(room);
        });
        // "Did you mean …?" for an answer sent: the store keeps it only for the latest one (ADR 0050).
        socket.on("answer:suggest", (p: { round?: unknown; answer?: unknown; suggestion?: unknown }) => {
          if (typeof p?.round === "number" && typeof p.answer === "string" && typeof p.suggestion === "string" && p.suggestion !== "") {
            this.o.dispatch({ type: "suggested", round: p.round, answer: p.answer, word: p.suggestion });
          }
        });
        socket.on("server:draining", () => void this.reconnect("draining", true));
        socket.on("disconnect", () => {
          if (this.socket !== socket) return;
          // Its sends fail now, not at their timeout: with a reconnect already under way (this is its
          // new socket), that includes its room:resume, and the reconnect goes on to its next try.
          this.failSends();
          if (!this.closed) void this.reconnect("dropped", true);
        });
        resolve(socket);
      });
    });
  }

  private drop(): void {
    const s = this.socket;
    this.socket = null;
    this.failSends();
    s?.removeAllListeners();
    s?.disconnect();
  }

  /**
   * Fails every send still waiting for its reply on the socket that's going, so call() resends it as
   * soon as the next connection is back. No reply can come on a closed socket, and socket.io-client
   * doesn't always say so: when it finds the connection dead at the moment of sending (engine.io's ping
   * check, after the clock jumped forward or the tab slept), it holds the packet in its buffer, closes,
   * and never fails a held packet's reply when the socket closes. Only ACK_TIMEOUT_MS would, 6 s later,
   * too late for an answer near the end of a round (#287).
   */
  private failSends(): void {
    const sends = [...this.waiting];
    this.waiting.clear();
    for (const fail of sends) fail(new Error("connection dropped"));
  }

  /** Reconnects (once at a time), with the jitter, and resumes the seat if there is one. */
  private reconnect(reason: "dropped" | "draining" | null, jitter: boolean): Promise<void> {
    this.reconnecting ??= this.doReconnect(reason, jitter).finally(() => {
      this.reconnecting = null;
    });
    return this.reconnecting;
  }

  private async doReconnect(reason: "dropped" | "draining" | null, jitter: boolean): Promise<void> {
    this.drop();
    if (reason) this.o.dispatch({ type: "reconnecting", reason });
    if (jitter) await this.wait(Math.random() * 2000);
    let refused = false;
    for (let attempt = 1; !this.closed; attempt++) {
      try {
        this.socket = await this.open();
        if (refused) {
          refused = false;
          this.o.dispatch({ type: "clearError" });
        }
        if (this.closed) {
          this.drop(); // closed while connecting
          return;
        }
        if (!this.seat) break;
        const seat = this.seat;
        const reply = await this.emit("room:resume", { roomCode: seat.roomCode, playerId: seat.playerId, token: seat.token });
        if (!this.seat) {
          // leave() went home while the resume was on its way (ADR 0131): the screen stays there. A seat
          // resumed anyway is dropped with this socket (it's a disconnected one again), and the next
          // connection holds no seat; one that failed left this socket holding none.
          if (!reply.ok) break;
          this.drop();
          continue;
        }
        if (reply.ok) {
          const next = { ...seat, token: String(reply.token) };
          this.setSeat(next);
          this.o.dispatch({ type: "resumed", seat: next });
          this.onState(reply.state as RoomSnapshot);
          this.restoreAnswer(reply.myAnswer);
          break;
        }
        if (reply.error === "bad_token" || reply.error === "not_found") {
          this.setSeat(null);
          this.o.dispatch({ type: "lost" });
          break;
        }
      } catch (err) {
        // No connection yet: try again. A refusal with a reason is shown meanwhile.
        const code = err instanceof Error ? err.message : "";
        if (REFUSALS.has(code)) {
          refused = true;
          this.o.dispatch({ type: "error", code });
        }
      }
      this.drop();
      await this.wait(Math.min(500 * 2 ** attempt, 5000));
    }
    if (!this.closed && this.socket) this.o.dispatch({ type: "online" });
  }

  /** Sleeps, unless the phone wakes up first. */
  private wait(ms: number): Promise<void> {
    return new Promise((resolve) => {
      const t = setTimeout(done, ms);
      function done() {
        clearTimeout(t);
        resolve();
      }
      this.wakeUp = () => {
        this.wakeUp = null;
        done();
      };
    });
  }

  /** An event and its reply; fails after ACK_TIMEOUT_MS without one, or at once if its socket drops first. */
  private async emit(event: string, payload: object): Promise<Reply> {
    const socket = this.socket;
    if (!socket?.connected) throw new Error("not connected");
    return new Promise<Reply>((resolve, reject) => {
      const fail = (err: Error) => {
        this.waiting.delete(fail);
        reject(err);
      };
      this.waiting.add(fail);
      socket
        .timeout(ACK_TIMEOUT_MS)
        .emitWithAck(event, payload)
        .then((reply: Reply) => {
          this.waiting.delete(fail);
          resolve(reply);
        }, fail);
    });
  }

  /**
   * An action; `resend`: if the reply doesn't come (no reply in time, or the connection dropped), send it
   * once more, after the reconnect when there is one.
   */
  private async call(event: string, payload: object, resend: boolean): Promise<Reply> {
    for (let attempt = 1; ; attempt++) {
      if (this.reconnecting) await this.reconnecting;
      try {
        return await this.emit(event, payload);
      } catch {
        if (!resend || attempt >= 2 || this.closed) return { ok: false, error: this.socket?.connected ? "unavailable" : "connect_failed" };
        await sleep(300);
      }
    }
  }

  private async checkWatchdog(): Promise<void> {
    const room = this.room;
    if (!room || room.deadline === null || this.reconnecting || !this.socket?.connected) return;
    const late = Date.now() + this.offset - room.deadline;
    if (late < WATCHDOG_LATE_MS || Date.now() - this.lastSyncAt < WATCHDOG_REPEAT_MS) return;
    this.lastSyncAt = Date.now();
    try {
      const reply = await this.emit("room:sync", {});
      if (reply.ok) {
        this.onState(reply.state as RoomSnapshot);
        this.restoreAnswer(reply.myAnswer);
      }
    } catch {
      // the disconnect handler deals with a dead connection
    }
  }
}
