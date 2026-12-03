// The browser tests (ADR 0119; runbook docs/runbooks/e2e.md). Two browser contexts act as two players
// against a running game: the local stack behind nginx (`make up`, E2E_TARGET=stack, the default), or
// the Node-only fake game in tests/fake-game (E2E_TARGET=fake), which skips the tests tagged @stack.
import { defineConfig, devices } from "@playwright/test";

const target = process.env.E2E_TARGET ?? "stack";
if (target !== "stack" && target !== "fake") {
  throw new Error(`E2E_TARGET must be stack or fake, not ${JSON.stringify(target)}`);
}

// A phone's screen for Firefox, which has no mobile emulation (isMobile is Chromium and WebKit only):
// the Pixel 7's viewport, without its user agent or touch.
const phoneViewport = devices["Pixel 7"].viewport;

export default defineConfig({
  testDir: "./specs",
  // Each test opens its own room, so tests don't share state; files run in parallel, a file's tests in order.
  fullyParallel: false,
  // A retry would hide a flaky test: one failure fails the run (the runbook says what to do with a flake).
  retries: 0,
  forbidOnly: !!process.env.CI,
  // A whole game is two short rounds and their results: well under a minute with RAREBIT_ROUND_SECONDS=5
  // and RAREBIT_MAX_ROUNDS=2 (the Makefile's e2e target says so).
  timeout: 120_000,
  expect: { timeout: 10_000 },
  grepInvert: target === "fake" ? /@stack/ : undefined,
  reporter: [["list"], ["html", { outputFolder: "playwright-report", open: "never" }]],
  outputDir: "test-results",
  use: {
    baseURL: process.env.E2E_BASE_URL ?? "http://127.0.0.1:8080",
    locale: "he-IL",
    trace: "retain-on-failure",
    screenshot: "only-on-failure",
  },
  projects: [
    { name: "chromium", use: { ...devices["Pixel 7"] } },
    { name: "firefox", use: { ...devices["Desktop Firefox"], viewport: phoneViewport } },
    { name: "webkit", use: { ...devices["iPhone 15"] } },
  ],
});
