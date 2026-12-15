// A TCP proxy in front of Redis for the failover tests. It does to a game pod's connections what the network does:
// - after a failover, the address leads to the new primary for new connections, and the open ones stay where they
//   are (a Service's or a DNS name's behavior);
// - a dead path: the open connections stay open (no reset, no FIN) and every byte on them is dropped, for good.
//   That's a frozen Redis, or packets dropped before TCP gives up (about 15 minutes on Linux): the client's kernel
//   sees no error, so nothing tells node-redis.
// - a connection that drops at a chosen moment: as the client sends a given command, which never reaches Redis.
import { connect, createServer, type Socket } from "node:net";
import type { AddressInfo } from "node:net";

export interface Target {
  host: string;
  port: number;
}

export interface TcpProxy {
  port: number;
  /** Where new connections go from now on; the open ones stay where they are. */
  setTarget(target: Target): void;
  /** Every connection open now goes dead for good, and so does each one opened within `newForMs`. */
  blackhole(newForMs?: number): void;
  /** Closes the next connection on which the client sends `text`, before Redis gets it, once. Resolves when it has. */
  cutAt(text: string): Promise<void>;
  close(): Promise<void>;
}

interface Conn {
  client: Socket;
  upstream: Socket;
  dead: boolean;
}

export async function startProxy(target: Target): Promise<TcpProxy> {
  let current = target;
  let deadUntil = 0;
  let cut: { text: string; done: () => void } | undefined;
  const conns = new Set<Conn>();
  const server = createServer((client) => {
    const conn: Conn = { client, upstream: connect(current), dead: Date.now() < deadUntil };
    conns.add(conn);
    const forward = (from: Socket, to: Socket) =>
      from.on("data", (bytes) => {
        if (cut && from === conn.client && bytes.includes(cut.text)) {
          conn.client.destroy(); // its close takes the upstream side with it
          cut.done();
          cut = undefined;
          return;
        }
        if (!conn.dead) to.write(bytes);
      });
    forward(conn.client, conn.upstream);
    forward(conn.upstream, conn.client);
    for (const s of [conn.client, conn.upstream]) {
      s.on("error", () => {});
      s.on("close", () => {
        conn.client.destroy();
        conn.upstream.destroy();
        conns.delete(conn);
      });
    }
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    port: (server.address() as AddressInfo).port,
    setTarget(t) {
      current = t;
    },
    blackhole(newForMs = 0) {
      for (const conn of conns) conn.dead = true;
      deadUntil = Date.now() + newForMs;
    },
    cutAt: (text) =>
      new Promise<void>((done) => {
        cut = { text, done };
      }),
    async close() {
      for (const conn of conns) {
        conn.client.destroy();
        conn.upstream.destroy();
      }
      await new Promise<void>((resolve) => server.close(() => resolve()));
    },
  };
}
