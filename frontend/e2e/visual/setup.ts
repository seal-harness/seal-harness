/**
 * Before a visual run: stop at once when this Chromium isn't the one the
 * references were drawn with (any other build may smooth text and edges
 * differently, so every pixel count and every approved hash would be wrong),
 * and clear the previous run's report so it can't mix with this one.
 */
import { rmSync } from 'node:fs'
import { chromium } from 'playwright'
import { LAUNCH_ARGS } from './browser.ts'
import { manifest, REPORT_DIR } from './scene.ts'

export function sameBrowser(running: string, references: string): string | null {
  return running === references
    ? null
    : `the references were drawn with ${references}, but this run uses ${running}. ` +
      'Run inside the Nix shell (its Playwright browsers), or redraw the references with draw-references.ts.'
}

export default async function setup(): Promise<void> {
  const browser = await chromium.launch({ args: LAUNCH_ARGS })
  const running = `chromium ${browser.version()}`
  await browser.close()
  const problem = sameBrowser(running, manifest.browser)
  if (problem) throw new Error(problem)
  rmSync(REPORT_DIR, { recursive: true, force: true })
}
