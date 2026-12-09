// Room codes, player ids, resume tokens and the hashes quick play keeps of seats' addresses.
import { createHash, randomBytes, randomInt, randomUUID } from "node:crypto";

// No 0/O, 1/I/L: a code is read aloud and typed on phones.
const CODE_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789";
export const ROOM_CODE = /^[ABCDEFGHJKMNPQRSTUVWXYZ23456789]{6}$/;

export function roomCode(): string {
  let code = "";
  for (let i = 0; i < 6; i++) code += CODE_ALPHABET[randomInt(CODE_ALPHABET.length)];
  return code;
}

export function playerId(): string {
  return randomUUID();
}

/** A resume token: the player keeps it; Redis keeps only its hash. */
export function token(): string {
  return randomBytes(24).toString("base64url");
}

export function tokenHash(t: string): string {
  return createHash("sha256").update(t).digest("hex");
}

/** A room's salt for its seats' address hashes (ADR 0144): random, one per room, kept with the hashes. */
export function addressSalt(): string {
  return randomBytes(16).toString("hex");
}

/**
 * A seat's address as quick play's vote compares it (ADR 0144): a hash salted per room, so the room keeps
 * no address and the same address hashes differently in every room. `address` is the address key the
 * limits count by (an IPv4 address, or an IPv6 /64).
 */
export function addressHash(salt: string, address: string): string {
  return createHash("sha256").update(`${salt}:${address}`).digest("hex").slice(0, 32);
}
