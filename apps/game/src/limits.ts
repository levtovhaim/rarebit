// Per-address rate limits that every pod shares (ADR 0130). A client address may open
// RATE_LIMIT_CONNECTIONS WebSockets, take RATE_LIMIT_JOINS seats (room:create, room:join, quickplay:join,
// room:rematch), open RATE_LIMIT_ROOMS rooms (room:create, quickplay:bots) and send RATE_LIMIT_REPORTS
// player reports (ADR 0134) per RATE_LIMIT_WINDOW_SECONDS,
// whichever pod it reaches. Each count is one Redis key per limit and address, `rb:limit:<limit>:<address>`, which expires
// with its window (a fixed window): an attack costs Redis one small key per address, not one entry per try.
//
// A limit that can't be checked (Redis failing) lets the action through: the limits protect Redis from
// growing, and a Redis that fails refuses the action itself anyway.
import { isIP } from "node:net";
import type { Redis } from "./store.js";

export type LimitName = "connections" | "joins" | "rooms" | "reports";

// Counts one try against each key, and starts each key's window on its first try (a key left without an
// expiry gets one too). Returns the position (1-based) of the first limit the try went over, and how long
// that key has left; 0 when it's under every limit.
const TAKE = `
local over, wait = 0, 0
for i, key in ipairs(KEYS) do
  local n = redis.call('INCR', key)
  if redis.call('PTTL', key) < 0 then redis.call('PEXPIRE', key, ARGV[1]) end
  if over == 0 and n > tonumber(ARGV[i + 1]) then
    over = i
    wait = redis.call('PTTL', key)
  end
end
return {over, wait}`;

export interface LimitOptions {
  windowSeconds: number;
  limits: Record<LimitName, number>;
  /** A check that failed (the action went through): counted and logged by the caller. */
  onError: (err: unknown) => void;
}

export interface Refusal {
  limit: LimitName;
  /** Until the address's window for that limit ends. */
  retryAfterMs: number;
}

export function createLimits(redis: Redis, opts: LimitOptions) {
  const windowMs = String(opts.windowSeconds * 1000);
  return {
    /**
     * Counts one try by `address` against each limit, and refuses it if it went over any. Fails open:
     * resolves null when Redis can't be asked.
     */
    async take(address: string, names: LimitName[]): Promise<Refusal | null> {
      try {
        const reply = (await redis.eval(TAKE, {
          keys: names.map((n) => `rb:limit:${n}:${address}`),
          arguments: [windowMs, ...names.map((n) => String(opts.limits[n]))],
        })) as [number, number];
        const [over, wait] = reply;
        if (!over) return null;
        return { limit: names[over - 1]!, retryAfterMs: Math.max(0, Number(wait)) };
      } catch (err) {
        opts.onError(err);
        return null;
      }
    },
  };
}

export type Limits = ReturnType<typeof createLimits>;

/**
 * The client's address: the entry `hops` from the end of X-Forwarded-For (each trusted proxy appends the
 * address it saw), or the peer's address with no trusted proxy. A port on the entry ("192.0.2.1:5000",
 * "[2001:db8::1]:5000", as an ALB writes it with its client-port option) is dropped. An entry that still
 * isn't an IP address (a client's own header with too few proxies in front) is ignored: the peer's address
 * counts instead. No peer address (the TCP connection already gone) counts as "invalid".
 */
export function clientAddress(peer: string | undefined, forwarded: string | string[] | undefined, hops: number): string {
  if (hops > 0 && typeof forwarded === "string") {
    const chain = forwarded.split(",").map((s) => s.trim()).filter(Boolean);
    const entry = withoutPort(chain[chain.length - hops] ?? "");
    if (entry && isIP(unmapped(entry))) return addressKey(entry);
  }
  return addressKey(peer ?? "");
}

/** "192.0.2.1:5000" as "192.0.2.1", "[2001:db8::1]:5000" as "2001:db8::1"; anything else as it is. */
function withoutPort(entry: string): string {
  const v4 = /^(\d{1,3}(?:\.\d{1,3}){3}):\d{1,5}$/.exec(entry);
  if (v4) return v4[1]!;
  const v6 = /^\[([0-9A-Fa-f:.]+)\](?::\d{1,5})?$/.exec(entry);
  return v6 ? v6[1]! : entry;
}

/** "::ffff:192.0.2.1" (an IPv4 client seen by a dual-stack listener) as "192.0.2.1". */
function unmapped(address: string): string {
  const m = /^::ffff:(\d{1,3}(?:\.\d{1,3}){3})$/i.exec(address);
  return m ? m[1]! : address;
}

/**
 * The key one client is counted under: an IPv4 address as it is, an IPv6 address by its /64 (one home or
 * phone gets a whole /64, and could pick a new address in it for every try). Anything else (never a peer's
 * address) is one shared "invalid" key.
 */
export function addressKey(raw: string): string {
  const address = unmapped(raw.trim());
  switch (isIP(address)) {
    case 4:
      return address;
    case 6:
      return `${ipv6Prefix64(address)}::/64`;
    default:
      return "invalid";
  }
}

/** The first four groups of an IPv6 address, written short (no leading zeros), e.g. "2001:db8:0:1". */
function ipv6Prefix64(address: string): string {
  const bare = address.split("%")[0]!.toLowerCase(); // no zone (fe80::1%eth0)
  const groups = (part: string) => (part === "" ? [] : part.split(":"));
  let all: string[];
  if (bare.includes("::")) {
    const [head, tail] = bare.split("::") as [string, string];
    const h = groups(head);
    const t = groups(tail);
    // An embedded IPv4 address at the end (::ffff:1.2.3.4 and the like) holds two groups.
    const width = t.length + (t.length > 0 && t[t.length - 1]!.includes(".") ? 1 : 0);
    all = [...h, ...Array<string>(Math.max(0, 8 - h.length - width)).fill("0"), ...t];
  } else {
    all = groups(bare);
  }
  return all
    .slice(0, 4)
    .map((g) => parseInt(g, 16).toString(16))
    .join(":");
}
