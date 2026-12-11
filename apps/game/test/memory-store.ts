// The game's store in memory, for unit tests of the engine: the same methods and the same answers as
// src/store.ts, without Redis. Rooms are kept as JSON, as in Redis, so a change the engine makes to an
// object it read never reaches the stored room unless it's written back. The checks the Lua scripts
// make (answers, votes) are made here against `now()`.
import { addressHash, addressSalt } from "../src/ids.js";
import type { Room, RoomType } from "../src/room.js";
import type { AnswerEvent, Store } from "../src/store.js";
import type { CategoryInfo } from "../src/rules.js";

export interface MemoryStore extends Store {
  /** Every key's raw value, for assertions: rooms as JSON. */
  readonly rooms: Map<string, string>;
  readonly stream: AnswerEvent[];
}

export function memoryStore(now: () => number = Date.now): MemoryStore {
  const rooms = new Map<string, string>();
  const tokens = new Map<string, Map<string, string>>();
  const addresses = new Map<string, Map<string, string>>();
  const answers = new Map<string, Map<string, string>>();
  const votes = new Map<string, Map<string, string>>();
  const reports = new Map<string, Map<string, string>>();
  const stream: AnswerEvent[] = [];
  let open: string | null = null;
  let categories: CategoryInfo[] | null = null;

  const read = (code: string): Room | null => {
    const raw = rooms.get(code);
    return raw ? (JSON.parse(raw) as Room) : null;
  };
  const hash = (m: Map<string, Map<string, string>>, key: string) => {
    if (!m.has(key)) m.set(key, new Map());
    return m.get(key)!;
  };

  const store = {
    rooms,
    stream,
    async readyWrite() {},
    async time() {
      return now();
    },
    async getRoom(code: string) {
      return read(code);
    },
    async createRoom(room: Room, playerId: string, tokenHash: string) {
      if (rooms.has(room.code)) return false;
      rooms.set(room.code, JSON.stringify(room));
      hash(tokens, room.code).set(playerId, tokenHash);
      return true;
    },
    async deleteRoom(code: string) {
      rooms.delete(code);
      tokens.delete(code);
      addresses.delete(code);
    },
    async updateRoom(code: string, change: (room: Room) => Room | null, record?: (next: Room) => AnswerEvent[]) {
      const cur = read(code);
      if (!cur) return null;
      const next = change(cur);
      if (!next) return null;
      // As the Lua script: the answer events are written with the room (ADR 0148).
      const events = record?.(next) ?? [];
      rooms.set(code, JSON.stringify(next));
      stream.push(...events);
      return next;
    },
    async setToken(code: string, playerId: string, tokenHash: string) {
      if (!rooms.has(code)) return false;
      hash(tokens, code).set(playerId, tokenHash);
      return true;
    },
    async tokenHash(code: string, playerId: string) {
      return tokens.get(code)?.get(playerId) ?? null;
    },
    async seatAddress(code: string, playerId: string, address: string) {
      if (!rooms.has(code)) return;
      const kept = hash(addresses, code);
      if (!kept.has("salt")) kept.set("salt", addressSalt());
      kept.set(playerId, addressHash(kept.get("salt")!, address));
    },
    async deleteToken(code: string, playerId: string) {
      tokens.get(code)?.delete(playerId);
    },
    async acceptAnswer(code: string, round: number, playerId: string, answer: string) {
      const r = read(code);
      if (!r) return "not_found";
      if (r.phase !== "round" || r.round !== round) return "not_accepting";
      if (r.deadline === null || now() > r.deadline) return "too_late";
      const p = r.players.find((x) => x.id === playerId);
      if (!p || p.eliminated || p.left) return "not_playing";
      hash(answers, `${code}:${round}`).set(playerId, answer);
      return "ok";
    },
    async markReported(code: string, reporterId: string, reportedId: string) {
      const made = hash(reports, code);
      const key = `${reporterId}:${reportedId}`;
      if (made.has(key)) return false;
      made.set(key, "1");
      return true;
    },
    async answers(code: string, round: number) {
      return new Map(answers.get(`${code}:${round}`) ?? []);
    },
    async acceptVote(code: string, round: number, voterId: string, ownerId: string, accept: boolean) {
      const r = read(code);
      if (!r) return "not_found";
      if (r.phase !== "voting" || r.round !== round) return "not_voting";
      if (r.deadline === null || now() > r.deadline) return "too_late";
      if (voterId === ownerId) return "not_allowed";
      if (!r.players.some((p) => p.id === voterId && !p.left)) return "not_allowed";
      if (!r.pending?.some((a) => a.playerId === ownerId && a.verdict === "unknown")) return "not_found";
      // As the Lua script: in quick play, one vote per address, none from the author's (ADR 0144).
      const kept = addresses.get(code);
      const mine = r.type === "public" ? kept?.get(voterId) : undefined;
      const theirs = mine ? kept?.get(ownerId) : undefined;
      const cast = hash(votes, `${code}:${round}`);
      let shared = false;
      for (const field of [...cast.keys()]) {
        const [owner, voter, at] = field.split(":");
        if (owner !== ownerId) continue;
        if (voter === voterId) cast.delete(field);
        else if (mine && mine !== theirs && at === mine) {
          cast.delete(field);
          shared = true;
        }
      }
      if (mine && mine === theirs) return "author_address";
      cast.set(mine ? `${ownerId}:${voterId}:${mine}` : `${ownerId}:${voterId}`, accept ? "1" : "0");
      return shared ? "shared_address" : "ok";
    },
    async votes(code: string, round: number) {
      const out = new Map<string, boolean[]>();
      for (const [field, value] of votes.get(`${code}:${round}`) ?? []) {
        const owner = field.split(":")[0]!;
        out.set(owner, [...(out.get(owner) ?? []), value === "1"]);
      }
      return out;
    },
    async dueRooms(before: number) {
      return [...rooms.values()]
        .map((raw) => JSON.parse(raw) as Room)
        .filter((r) => r.deadline !== null && r.deadline <= before)
        .map((r) => r.code);
    },
    async overdueRooms(before: number) {
      return [...rooms.values()].filter((raw) => {
        const d = (JSON.parse(raw) as Room).deadline;
        return d !== null && d <= before;
      }).length;
    },
    async claim() {
      return true;
    },
    async settle() {},
    async release() {},
    async unclaim() {},
    async openQuickplayRoom() {
      return open;
    },
    async claimOpenQuickplay(expected: string, code: string) {
      if ((open ?? "") !== expected) return false;
      open = code;
      return true;
    },
    async touchOpenQuickplay() {},
    async closeQuickplay(code: string) {
      if (open === code) open = null;
    },
    async activeRooms() {
      // As the store's gauge: the players' rooms, never the synthetic canary's (ADR 0140).
      const count = (type: RoomType) =>
        [...rooms.values()].map((raw) => JSON.parse(raw) as Room).filter((r) => r.type === type && !r.synthetic).length;
      return { private: count("private"), public: count("public") };
    },
    async prune() {},
    async setSharedCategories(list: CategoryInfo[]) {
      categories = list;
    },
    async sharedCategories() {
      return categories;
    },
  };
  // Every method the real store has, so an engine change that calls a new one fails to compile here.
  const typed: Store = store;
  void typed;
  return store;
}
