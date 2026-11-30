import { defineConfig, devices } from '@playwright/test'

/**
 * Playwright config for the Phase 7b capstone E2E.
 *
 * The `seal serve` Haskell gateway (which serves the built SPA + the REST
 * API + the WS stream) needs the Nix dev shell + a `cabal run` build, so we
 * can't use Playwright's built-in `webServer` (it has no notion of nix).
 * Instead `globalSetup` spawns `nix develop --command cabal run seal -- serve`
 * as a child process and waits for `/api/health` to go 200; the teardown it returns
 * kills the process tree.
 */
export default defineConfig({
  testDir: './e2e',
  fullyParallel: false, // one seal-serve instance per run
  forbidOnly: !!process.env.CI,
  retries: process.env.CI ? 0 : 0,
  workers: 1, // serialize; the shared server can't handle concurrent runs
  // In CI an HTML report too, uploaded when a test fails.
  reporter: process.env.CI ? [['line'], ['html', { open: 'never' }]] : 'list',
  globalSetup: './e2e/global-setup.ts',
  use: {
    baseURL: process.env.SEAL_E2E_BASE_URL ?? `http://localhost:${process.env.SEAL_E2E_PORT ?? 18080}`,
    headless: true,
    // There are no retries, so keep the trace of every failed test.
    trace: 'retain-on-failure',
  },
  projects: [
    {
      name: 'chromium',
      use: { ...devices['Desktop Chrome'] },
    },
  ],
})