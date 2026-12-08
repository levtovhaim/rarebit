// One step at a time across the suite's workers: the projects (Chromium, Firefox, WebKit) run side by side
// against one game, and some steps share the game's state, such as quick play's one open room. A directory
// made with mkdir is the lock (made or refused in one step, on every OS), one per game address.
import { createHash } from "node:crypto";
import { mkdirSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "./game";

/** A lock older than this was left by a run that stopped without letting go: it's taken over. */
const STALE_MS = 60_000;

const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

/**
 * Runs `step` while no other worker runs a step of the same name against the same game (`baseURL`). Waits for
 * the lock as long as the test may run; how long it waited goes into the test's report.
 */
export async function exclusive<T>(name: string, baseURL: string, step: () => Promise<T>): Promise<T> {
  const key = createHash("sha256").update(baseURL).digest("hex").slice(0, 12);
  const lock = join(tmpdir(), `rarebit-e2e-${name}-${key}.lock`);
  const started = Date.now();
  for (;;) {
    try {
      mkdirSync(lock);
      break;
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code !== "EEXIST") throw err;
      try {
        if (Date.now() - statSync(lock).mtimeMs > STALE_MS) rmSync(lock, { recursive: true, force: true });
      } catch {
        // let go of meanwhile: try again
      }
      await sleep(100);
    }
  }
  const waited = Date.now() - started;
  if (waited >= 1000) test.info().annotations.push({ type: `waited for ${name}`, description: `${(waited / 1000).toFixed(1)} s` });
  try {
    return await step();
  } finally {
    rmSync(lock, { recursive: true, force: true });
  }
}
