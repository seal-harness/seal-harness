/// <reference types="vitest/config" />
import { defineConfig, mergeConfig } from 'vite'
import { playwright } from '@vitest/browser-playwright'
import viteConfig from './vite.config'

// Named test groups, each with its own per-test limit (a hang or a real-time
// wait fails fast instead of stretching the run):
// - core: the new app's core, in Node. Any DOM use there fails the test.
// - ui: the new app's screens (src/ui, src/app), in jsdom.
// - browser: real Chromium and WebKit. Defined only when asked for by name
//   (`npm run test:browser`), so a plain run never starts a browser.
const args = process.argv
const wantsBrowser = args.some(
  (arg, i) => (arg === '--project' && /browser/.test(args[i + 1] ?? '')) || /^--project=.*browser/.test(arg),
)

const browserTests = '**/*.browser.test.tsx'

const core = {
  extends: true,
  test: {
    name: 'core',
    environment: 'node',
    globals: true,
    include: ['src/core/**/*.test.ts'],
    // Slowest today: a 125 ms property run.
    testTimeout: 1000,
  },
}

const ui = {
  extends: true,
  test: {
    name: 'ui',
    environment: 'jsdom',
    globals: true,
    setupFiles: ['./src/test-setup.ts'],
    include: ['src/{ui,app}/**/*.test.{ts,tsx}', 'src/styles/**/*.test.ts'],
    exclude: [browserTests, '**/node_modules/**'],
    testTimeout: 2000,
  },
}

const browser = {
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
      projects: wantsBrowser ? [core, ui, browser] : [core, ui],
      // `npm run coverage`: the new app only, measured by the core and ui
      // groups. The browser group is not measured, though it proves much of
      // src/ui. Targets: src/core 95 on every figure,
      // src/ui 80 % of lines. The thresholds are today's figures rounded
      // down, so coverage can only rise; raise them as it does.
      coverage: {
        provider: 'v8',
        include: ['src/core/**/*.{ts,tsx}', 'src/ui/**/*.{ts,tsx}'],
        exclude: ['**/*.test.{ts,tsx}', '**/*.browser.test.tsx', 'src/core/connection/fakePorts.ts', 'src/core/recording/testing.ts', 'src/ui/**/testing.ts'],
        reporter: ['text-summary', 'json-summary', 'html'],
        reportsDirectory: 'coverage',
        thresholds: {
          'src/core/**': { lines: 90, branches: 76, functions: 86, statements: 86 },
          'src/ui/**': { lines: 17 },
        },
      },
    },
  }),
)
