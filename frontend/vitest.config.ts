/// <reference types="vitest/config" />
import { defineConfig, mergeConfig } from 'vite'
import { playwright } from '@vitest/browser-playwright'
import viteConfig from './vite.config'

// Browser tests start real Chromium and WebKit, so their project exists only
// when asked for by name (`npm run test:browser`). A plain `vitest run`
// runs the unit tests exactly as before.
const args = process.argv
const wantsBrowser = args.some(
  (arg, i) => (arg === '--project' && /browser/.test(args[i + 1] ?? '')) || /^--project=.*browser/.test(arg),
)

const unit = {
  environment: 'jsdom',
  globals: true,
  setupFiles: ['./src/test-setup.ts'],
  include: ['src/**/*.{test,spec}.{ts,tsx}'],
  exclude: ['src/**/*.browser.test.tsx', '**/node_modules/**'],
}

const browserProject = {
  extends: './vite.config.ts',
  test: {
    name: 'browser',
    include: ['src/**/*.browser.test.tsx'],
    testTimeout: 5000,
    browser: {
      enabled: true,
      headless: true,
      screenshotFailures: false,
      provider: playwright(),
      viewport: { width: 800, height: 600 },
      instances: [{ browser: 'chromium' as const }, { browser: 'webkit' as const }],
    },
  },
}

export default mergeConfig(
  viteConfig,
  defineConfig({
    test: {
      passWithNoTests: true,
      ...(wantsBrowser ? { projects: [{ extends: true, test: { name: 'unit', ...unit } }, browserProject] } : unit),
    },
  }),
)
