// A socket.io-client stand-in for the connection's tests: it connects at once and answers each event
// from `fake.replies`, by event name; what was sent is in `fake.sent`, and each socket's own events in its
// `events`. In a test file:
//   vi.mock("socket.io-client", async () => ({ io: (await import("./fake-socket")).fakeIo }));
type Handler = (...args: any[]) => void;

export const fake = {
  replies: {} as Record<string, (payload: any) => unknown>,
  sent: [] as Array<{ event: string; payload: any }>,
  /** Every socket the connection opened, oldest first. */
  sockets: [] as FakeSocket[],
  /** The next sockets' handshakes the game refuses, with these messages (connect_error), in order. */
  refusals: [] as string[],
  reset() {
    this.replies = {};
    this.sent.length = 0;
    this.sockets.length = 0;
    this.refusals.length = 0;
  },
};

export class FakeSocket {
  connected = true;
  /** The events sent on this socket, in order. */
  readonly events: string[] = [];
  private handlers = new Map<string, Handler[]>();

  constructor() {
    fake.sockets.push(this);
    const refusal = fake.refusals.shift();
    setTimeout(() => (refusal ? this.fire("connect_error", new Error(refusal)) : this.fire("connect")), 0);
  }

  on(event: string, fn: Handler) {
    this.handlers.set(event, [...(this.handlers.get(event) ?? []), fn]);
    return this;
  }

  once(event: string, fn: Handler) {
    const wrapped: Handler = (...args) => {
      this.handlers.set(event, (this.handlers.get(event) ?? []).filter((h) => h !== wrapped));
      fn(...args);
    };
    return this.on(event, wrapped);
  }

  removeAllListeners(event?: string) {
    if (event) this.handlers.delete(event);
    else this.handlers.clear();
    return this;
  }

  disconnect() {
    this.connected = false;
    return this;
  }

  /**
   * As socket.io-client's: the reply, or "operation has timed out" once `ms` pass without one. Closing the
   * socket doesn't fail a reply still to come: socket.io-client doesn't either, for a packet it held in its
   * buffer because it found the connection dead at the moment of sending.
   */
  timeout(ms: number) {
    return {
      emitWithAck: (event: string, payload: any) => {
        fake.sent.push({ event, payload });
        this.events.push(event);
        return new Promise((resolve, reject) => {
          const timer = setTimeout(() => reject(new Error("operation has timed out")), ms);
          Promise.resolve(fake.replies[event]?.(payload) ?? { ok: false, error: "bad_request" }).then(
            (reply) => {
              clearTimeout(timer);
              resolve(reply);
            },
            (err) => {
              clearTimeout(timer);
              reject(err);
            },
          );
        });
      },
    };
  }

  /** Pushes a server event to the connection, as the game would. */
  fire(event: string, ...args: unknown[]) {
    for (const h of this.handlers.get(event) ?? []) h(...args);
  }
}

export const fakeIo = () => new FakeSocket();

/** The connection listens for the page coming back into view; the tests run without a page. */
export function withoutPage(): void {
  (globalThis as any).document = { visibilityState: "visible", addEventListener() {}, removeEventListener() {} };
}
