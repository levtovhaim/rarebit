#!/usr/bin/env python3
"""The records a domain has now, from the name servers that serve it, not from a resolver's memory.

    python3 platform/dns_now.py <name> <type>...     prints "<type> <value>" per record; exit 1 when nobody answers

A resolver repeats what it heard until the record's time is up. For a domain that has just moved to other name servers
that can be two days, while Let's Encrypt already asks the new ones: platform/server.sh has to see what Let's Encrypt
will (ADR 0187). So this starts at the root and follows each referral down, then asks every name server of the domain,
over TCP. When they don't agree, every value is printed.
"""

from __future__ import annotations

import ipaddress
import secrets
import socket
import struct
import sys

TYPES = {"A": 1, "NS": 2, "AAAA": 28, "CAA": 257}
ROOTS = ["198.41.0.4", "199.7.83.42", "193.0.14.129"]  # a, l and k.root-servers.net: they never change
TIMEOUT = 5


class NoAnswer(Exception):
    """No name server gave a usable answer."""


def question(name: str, kind: int, ident: int) -> bytes:
    labels = b"".join(bytes([len(part)]) + part.encode("ascii") for part in name.rstrip(".").split("."))
    return struct.pack(">6H", ident, 0, 1, 0, 0, 0) + labels + b"\0" + struct.pack(">2H", kind, 1)


def read_name(data: bytes, at: int) -> tuple[str, int]:
    """The name at that place, and where the data goes on after it. Names may point back into the message."""
    parts, after = [], None
    for _ in range(128):
        size = data[at]
        if size >= 0xC0:
            after = at + 2 if after is None else after
            at = struct.unpack_from(">H", data, at)[0] & 0x3FFF
        elif size == 0:
            return ".".join(parts).lower(), at + 1 if after is None else after
        else:
            parts.append(data[at + 1 : at + 1 + size].decode("ascii", "replace"))
            at += 1 + size
    raise ValueError("a name that never ends")


def value(kind: int, data: bytes, at: int, size: int) -> str:
    raw = data[at : at + size]
    if kind in (TYPES["A"], TYPES["AAAA"]):
        return str(ipaddress.ip_address(raw))
    if kind == TYPES["NS"]:
        return read_name(data, at)[0]
    tag_end = 2 + raw[1]  # CAA: flags, the tag's length, the tag, the value
    return f'{raw[0]} {raw[2:tag_end].decode("ascii", "replace")} "{raw[tag_end:].decode("ascii", "replace")}"'


def parse(data: bytes, ident: int) -> dict:
    got, flags, questions, *counts = struct.unpack_from(">6H", data)
    if got != ident or not flags & 0x8000 or flags & 0xF not in (0, 3):  # 3: there's no such name
        raise ValueError("not an answer")
    at = 12
    for _ in range(questions):
        at = read_name(data, at)[1] + 4
    sections = []
    for count in counts:
        records = []
        for _ in range(count):
            name, at = read_name(data, at)
            kind, _, _, size = struct.unpack_from(">2HIH", data, at)
            at += 10
            if kind in TYPES.values():
                records.append((name, kind, value(kind, data, at, size)))
            at += size
        sections.append(records)
    return {"final": bool(flags & 0x0400), "answer": sections[0], "authority": sections[1], "extra": sections[2]}


def send(address: str, query: bytes) -> bytes:
    with socket.create_connection((address, 53), timeout=TIMEOUT) as conn, conn.makefile("rb") as reader:
        conn.sendall(struct.pack(">H", len(query)) + query)
        size = struct.unpack(">H", reader.read(2))[0]
        return reader.read(size)


def ask(address: str, name: str, kind: int) -> dict | None:
    ident = secrets.randbelow(0x10000)
    try:
        return parse(send(address, question(name, kind, ident)), ident)
    except (OSError, ValueError, IndexError, struct.error):
        return None


def address_of(server: str) -> str | None:
    try:
        return socket.getaddrinfo(server, 53, socket.AF_INET, socket.SOCK_STREAM)[0][4][0]
    except OSError:
        return None


def servers_of(name: str) -> list[str]:
    """The addresses of the name servers the domain has now, one per server."""
    servers = ROOTS
    for _ in range(8):
        reply = next((r for r in (ask(s, name, TYPES["NS"]) for s in servers) if r), None)
        if not reply:
            break
        if reply["final"]:
            return servers
        glue = {n: v for n, kind, v in reply["extra"] if kind == TYPES["A"]}
        names = [v for _, kind, v in reply["authority"] if kind == TYPES["NS"]]
        servers = [a for a in (glue.get(n) or address_of(n) for n in names) if a]
    raise NoAnswer(name)


def records(name: str, types: list[str]) -> list[str]:
    servers = servers_of(name)
    lines = []
    for kind in types:
        replies = [r for r in (ask(s, name, TYPES[kind]) for s in servers) if r and r["final"]]
        if not replies:
            raise NoAnswer(f"{name} {kind}")
        lines += sorted({f"{kind} {v}" for r in replies for n, k, v in r["answer"] if n == name and k == TYPES[kind]})
    return lines


def main(args: list[str]) -> int:
    if len(args) < 2 or any(kind not in TYPES for kind in args[1:]):
        print(__doc__, file=sys.stderr)
        return 2
    try:
        lines = records(args[0].lower(), args[1:])
    except NoAnswer as missing:
        print(f"dns_now: no name server answered about {missing}", file=sys.stderr)
        return 1
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
