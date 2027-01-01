import { defineConfig, devices } from '@playwright/test'

/**
 * Playwright config for the app tests against the real `seal serve` gateway.
 *
 * Every worker starts a gateway of its own (e2e/fixtures.ts) on port
 * SEAL_E2E_PORT + 1 + 2 x its slot (stride 2, leaving the preview port free),
 * with its own home, its own scripted Ollama
 * and OpenAI mock, and sets it up once; so tests run fully parallel and
 * none depends on another having run first. globalSetup only makes sure
 * there is a built app and one gateway binary (SEAL_BIN, or built once).
 * SEAL_E2E_WORKERS sets the number of workers (4 by default).
 */
const CI = !!process.env.CI

export default defineConfig({
  testDir: './e2e',
  fullyParallel: true,
  workers: Number(process.env.SEAL_E2E_WORKERS ?? 4),
  forbidOnly: CI,
  // In CI one retry, only to record a trace of the failure; a test that
  // passes on the retry still fails the run.
  retries: CI ? 1 : 0,
  failOnFlakyTests: CI,
  // In CI an HTML report too, uploaded when a test fails.
  reporter: CI ? [['line'], ['html', { open: 'never' }]] : 'list',
  globalSetup: './e2e/global-setup.ts',
  use: {
    headless: true,
    trace: 'retain-on-failure',
  },
  // The spec that waits for a schedule's run and for Ollama to be asked
  // again spends most of its two minutes waiting on a gateway of its own.
  // It is a project of its own, listed first, so a worker starts it at once
  // and the rest run beside it instead of after it.
  projects: [
    {
      name: 'waits',
      testMatch: /34-live-without-reloading\.spec\.ts/,
      use: { ...devices['Desktop Chrome'] },
    },
    {
      name: 'chromium',
      testIgnore: /34-live-without-reloading\.spec\.ts/,
      use: { ...devices['Desktop Chrome'] },
    },
  ],
})
