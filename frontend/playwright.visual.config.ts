import { defineConfig } from '@playwright/test'
import { CONTEXT, LAUNCH_ARGS } from './e2e/visual/browser.ts'

/**
 * Pixel-for-pixel checks of the new app's screens against the design's
 * references (`npm run test:visual`). Separate from the normal e2e run: no
 * gateway is started, the built app is served from dist/ through request
 * interception, and every answer comes from fixed example data. The files
 * end in .visual.ts, so the normal run never picks them up.
 */
export default defineConfig({
  testDir: './e2e/visual',
  testMatch: '**/*.visual.ts',
  outputDir: './test-results/visual',
  fullyParallel: true,
  forbidOnly: !!process.env.CI,
  retries: 0,
  reporter: 'list',
  use: {
    browserName: 'chromium',
    headless: true,
    launchOptions: { args: LAUNCH_ARGS },
    ...CONTEXT,
  },
})
