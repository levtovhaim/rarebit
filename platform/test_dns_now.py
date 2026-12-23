#!/usr/bin/env python3
"""Tests for dns_now.py, run by platform/test-server.sh. The name servers are a table: nothing reaches the network."""

import contextlib
import io
import struct
import unittest
from unittest import mock

import dns_now

A, NS, CAA = dns_now.TYPES["A"], dns_now.TYPES["NS"], dns_now.TYPES["CAA"]
ROOT, TLD, OLD, NEW, NEW2 = dns_now.ROOTS[0], "192.0.2.1", "192.0.2.2", "192.0.2.3", "192.0.2.4"


def wire(name):
    return b"".join(bytes([len(p)]) + p.encode() for p in name.split(".")) + b"\0"


def data(kind, text):
    if kind == A:
        return bytes(int(p) for p in text.split("."))
    if kind == NS:
        return wire(text)
    flags, tag, val = text.split(" ")
    return bytes([int(flags), len(tag)]) + tag.encode() + val.strip('"').encode()


def reply(query, final=False, answer=(), authority=(), extra=(), code=0):
    out = query[:2] + struct.pack(">5H", 0x8000 | (0x0400 if final else 0) | code, 1, len(answer), len(authority), len(extra))
    out += query[12:]
    for name, kind, text in (*answer, *authority, *extra):
        # the question's own name is written as a pointer to it, as real servers do
        out += (b"\xc0\x0c" if name == "example.app" else wire(name)) + struct.pack(">2HIH", kind, 1, 60, len(data(kind, text)))
        out += data(kind, text)
    return out


class World:
    """example.app has moved from OLD to NEW: the registry says so, and OLD still answers whoever asks it."""

    def __init__(self, **changes):
        self.servers = {
            ROOT: {"authority": [("app", NS, "ns.tld")], "extra": [("ns.tld", A, TLD)]},
            TLD: {"authority": [("example.app", NS, "ns1.new"), ("example.app", NS, "ns2.new")], "extra": [("ns1.new", A, NEW)]},
            OLD: {"final": True, "records": {A: ["198.51.100.9"]}},
            NEW: {"final": True, "records": {A: ["192.0.2.10"], CAA: ['0 issue "letsencrypt.org"']}},
            NEW2: {"final": True, "records": {A: ["192.0.2.10"], CAA: ['0 issue "letsencrypt.org"']}},
        }
        self.servers.update({globals()[k]: v for k, v in changes.items()})

    def send(self, address, query):
        server = self.servers.get(address)
        if server is None:
            raise TimeoutError
        if isinstance(server, bytes):
            return query[:2] + server
        kind = struct.unpack(">H", query[-4:-2])[0]
        if kind in server.get("silent", ()):
            raise TimeoutError
        plain = {k: v for k, v in server.items() if k not in ("records", "silent")}
        return reply(query, answer=[("example.app", kind, v) for v in server.get("records", {}).get(kind, [])], **plain)


def run(world, *types, name="example.app"):
    out, err = io.StringIO(), io.StringIO()
    with (
        mock.patch.object(dns_now, "send", world.send),
        mock.patch.object(dns_now, "address_of", {"ns2.new": NEW2}.get),
        contextlib.redirect_stdout(out),
        contextlib.redirect_stderr(err),
    ):
        return dns_now.main([name, *types]), out.getvalue().split("\n")[:-1]


class DnsNow(unittest.TestCase):
    def test_the_servers_the_registry_names_now(self):
        self.assertEqual(run(World(), "A", "AAAA", "CAA"), (0, ["A 192.0.2.10", 'CAA 0 issue "letsencrypt.org"']))

    def test_the_name_in_capitals(self):
        self.assertEqual(run(World(), "A", name="Example.APP"), (0, ["A 192.0.2.10"]))

    def test_servers_that_disagree_show_every_value(self):
        world = World(NEW2={"final": True, "records": {A: ["198.51.100.9"]}})
        self.assertEqual(run(world, "A"), (0, ["A 192.0.2.10", "A 198.51.100.9"]))

    def test_one_silent_server_is_passed_over(self):
        self.assertEqual(run(World(NEW2=None), "A"), (0, ["A 192.0.2.10"]))

    def test_nobody_answers(self):
        self.assertEqual(run(World(NEW=None, NEW2=None), "A")[0], 1)
        self.assertEqual(run(World(ROOT=None), "A")[0], 1)

    def test_nobody_answers_about_one_type(self):
        silent = {"final": True, "silent": [A]}
        self.assertEqual(run(World(NEW=silent, NEW2=silent), "A")[0], 1)

    def test_an_error_is_no_answer(self):
        broken = {"final": True, "code": 2}
        self.assertEqual(run(World(NEW=broken, NEW2=broken), "A")[0], 1)

    def test_no_such_record_is_an_answer(self):
        empty = {"final": True}
        self.assertEqual(run(World(NEW=empty, NEW2=empty), "A"), (0, [""]))

    def test_bytes_that_are_no_message(self):
        for junk in (b"", b"\x84\x00", b"\x84\x00\0\0\0\1\0\0\0\0\xc0\x0c", b"\xff" * 40):
            self.assertEqual(run(World(NEW=junk, NEW2=junk), "A")[0], 1, junk)

    def test_an_unknown_type(self):
        self.assertEqual(run(World(), "MX")[0], 2)


if __name__ == "__main__":
    unittest.main()
