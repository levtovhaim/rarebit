// A socket.io-client stand-in for the connection's tests: it connects at once and answers each event
// from `fake.replies`, by event name; what was sent is in `fake.sent`. In a test file:
//   vi.mock("socket.io-client", async () => ({ io: (await import("./fake-socket")).fakeIo }));
type Handler = (...args: any[]) => void;

export const fake = {
  replies: {} as Record<string, (payload: any) => unknown>,
  sent: [] as Array<{ event: string; payload: any }>,
  reset() {
    this.replies = {};
    this.sent.length = 0;
  },
};

export class FakeSocket {
  connected = true;
  private handlers = new Map<string, Handler[]>();

  constructor() {
    setTimeout(() => this.fire("connect"), 0);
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

  timeout() {
    return {
      emitWithAck: async (event: string, payload: any) => {
        fake.sent.push({ event, payload });
        return fake.replies[event]?.(payload) ?? { ok: false, error: "bad_request" };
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
