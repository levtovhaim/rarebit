// The per-address limits' pure parts (ADR 0130): which key a client is counted under, and failing open.
// Counting across pods against a real Redis is in game.integration.test.ts.
import { describe, expect, it, vi } from "vitest";
import { addressKey, clientAddress, createLimits } from "../src/limits.js";
import type { Redis } from "../src/store.js";

describe("addressKey", () => {
  it.each([
    { raw: "203.0.113.7", key: "203.0.113.7" },
    { raw: " 203.0.113.7 ", key: "203.0.113.7" },
    // An IPv4 client as a dual-stack listener sees it: the same key as plain IPv4.
    { raw: "::ffff:203.0.113.7", key: "203.0.113.7" },
    { raw: "::FFFF:203.0.113.7", key: "203.0.113.7" },
    // IPv6 by its /64, however it's written.
    { raw: "2001:db8:1:2:3:4:5:6", key: "2001:db8:1:2::/64" },
    { raw: "2001:0db8:0001:0002:ffff:ffff:ffff:ffff", key: "2001:db8:1:2::/64" },
    { raw: "2001:DB8:1:2::9", key: "2001:db8:1:2::/64" },
    { raw: "2001:db8::1", key: "2001:db8:0:0::/64" },
    { raw: "::1", key: "0:0:0:0::/64" },
    { raw: "fe80::1%eth0", key: "fe80:0:0:0::/64" },
    { raw: "64:ff9b::192.0.2.1", key: "64:ff9b:0:0::/64" },
    // Never a real peer address: one shared key, never the text itself in a Redis key.
    { raw: "not-an-address", key: "invalid" },
    { raw: "", key: "invalid" },
    { raw: "203.0.113.7:443", key: "invalid" },
  ])("$raw → $key", ({ raw, key }) => {
    expect(addressKey(raw)).toBe(key);
  });

  it("gives every address in one /64 the same key, and the next /64 another", () => {
    expect(addressKey("2001:db8:aa:bb::1")).toBe(addressKey("2001:db8:aa:bb:ffff:1234:5678:9abc"));
    expect(addressKey("2001:db8:aa:bb::1")).not.toBe(addressKey("2001:db8:aa:bc::1"));
  });
});

describe("clientAddress", () => {
  const peer = "10.0.1.5"; // the load balancer, as the pod sees it

  it.each([
    { name: "the peer with no trusted proxy", xff: "198.51.100.9", hops: 0, want: peer },
    { name: "the entry the one trusted proxy appended", xff: "198.51.100.9", hops: 1, want: "198.51.100.9" },
    // A client's own X-Forwarded-For comes first; the proxy appends the real address last.
    { name: "the last entry, not one the client wrote", xff: "1.2.3.4, 198.51.100.9", hops: 1, want: "198.51.100.9" },
    { name: "two hops back with two proxies", xff: "198.51.100.9, 10.0.2.2", hops: 2, want: "198.51.100.9" },
    { name: "an IPv6 client by its /64", xff: "2001:db8:5:6::77", hops: 1, want: "2001:db8:5:6::/64" },
    { name: "the peer when the header is missing", xff: undefined, hops: 1, want: peer },
    { name: "the peer when the chain is shorter than the hops", xff: "198.51.100.9", hops: 2, want: peer },
    { name: "the peer when the entry isn't an address", xff: "198.51.100.9, evil", hops: 1, want: peer },
    { name: "the peer for a repeated header (a list)", xff: ["198.51.100.9", "198.51.100.10"], hops: 1, want: peer },
    // An ALB with its client-port option writes the client's port too.
    { name: "an IPv4 entry without its port", xff: "198.51.100.9:51234", hops: 1, want: "198.51.100.9" },
    { name: "an IPv6 entry without its brackets and port", xff: "[2001:db8:5:6::77]:51234", hops: 1, want: "2001:db8:5:6::/64" },
    { name: "the peer for an entry with a port and no address", xff: "evil:51234", hops: 1, want: peer },
  ])("takes $name", ({ xff, hops, want }) => {
    expect(clientAddress(peer, xff, hops)).toBe(want);
  });

  it("counts a handshake with no peer address (the connection already gone) as one shared key", () => {
    expect(clientAddress(undefined, undefined, 0)).toBe("invalid");
    expect(clientAddress(undefined, "198.51.100.9", 1)).toBe("198.51.100.9");
  });
});

describe("createLimits", () => {
  it("lets the try through when Redis fails, and reports the error", async () => {
    const failing = { eval: vi.fn().mockRejectedValue(new Error("OOM command not allowed")) } as unknown as Redis;
    const onError = vi.fn();
    const limits = createLimits(failing, { windowSeconds: 60, limits: { connections: 1, joins: 1, rooms: 1, reports: 1 }, onError });
    expect(await limits.take("203.0.113.7", ["joins", "rooms"])).toBeNull();
    expect(onError).toHaveBeenCalledOnce();
  });

  it("asks Redis once per try, with one key per limit and the address", async () => {
    const evalFn = vi.fn().mockResolvedValue([2, 41_500]);
    const limits = createLimits({ eval: evalFn } as unknown as Redis, {
      windowSeconds: 60,
      limits: { connections: 120, joins: 30, rooms: 10, reports: 10 },
      onError: () => {},
    });
    expect(await limits.take("203.0.113.7", ["joins", "rooms"])).toEqual({ limit: "rooms", retryAfterMs: 41_500 });
    expect(evalFn).toHaveBeenCalledOnce();
    expect(evalFn.mock.calls[0]![1]).toEqual({
      keys: ["rb:limit:joins:203.0.113.7", "rb:limit:rooms:203.0.113.7"],
      arguments: ["60000", "30", "10"],
    });
  });
});
