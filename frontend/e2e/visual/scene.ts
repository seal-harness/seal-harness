/**
 * Draws one app scene and compares it with the design's reference, pixel
 * for pixel. The result is written to test-results/visual-report/<scene>/:
 * expected.png, actual.png, difference.png and result.json. It is a report,
 * not a gate: a difference doesn't fail the test, but a scene that can't be
 * drawn as intended (an unanswered request, a page that never settles, a
 * reference that doesn't match its hash) does.
 */
import { createHash } from 'node:crypto'
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { expect, type Page } from '@playwright/test'
import { compare } from './compare.ts'
import { NOW } from './fixtures.ts'
import { ORIGIN, serve, type Api, type Stream } from './serve.ts'

const here = dirname(fileURLToPath(import.meta.url))
export const REPORT_DIR = join(here, '..', '..', 'test-results', 'visual-report')

type ManifestPage = { file: string; title: string; width: number; height: number }
const manifest = JSON.parse(readFileSync(join(here, 'reference', 'manifest.json'), 'utf8')) as { browser: string; pages: ManifestPage[] }

export type Scene = {
  /** The reference's name, e.g. WorkSession.light; a .dark name is drawn with the system set to dark. */
  name: string
  /** The app address the scene opens. */
  path: string
  api: Api
  stream: Stream
  /** A person's clicks and typing after the page has loaded. */
  act?: (page: Page) => Promise<void>
  /** Shown once the scene is drawn as intended. */
  ready: (page: Page) => Promise<void>
}

export type SceneResult = {
  name: string
  title: string
  differing: number
  total: number
  largest: number
  sameSize: boolean
  boxes: { x: number; y: number; width: number; height: number; pixels: number }[]
  browser: string
}

/** The committed reference, checked against its hash list first. */
function reference(name: string): Buffer {
  const dir = join(here, 'reference', process.platform)
  const png = `${name}.png`
  const sums = readFileSync(join(dir, 'SHA256SUMS'), 'utf8')
  const want = sums.split('\n').find((l) => l.endsWith(`  ${png}`))?.slice(0, 64)
  const data = readFileSync(join(dir, png))
  const got = createHash('sha256').update(data).digest('hex')
  if (want !== got) throw new Error(`${png} doesn't match its hash in reference/${process.platform}/SHA256SUMS`)
  return data
}

/** Screenshots until two in a row are identical. */
async function settled(page: Page): Promise<Buffer> {
  let last = await page.screenshot({ animations: 'disabled', caret: 'hide' })
  for (let i = 0; i < 30; i++) {
    await page.waitForTimeout(100)
    const next = await page.screenshot({ animations: 'disabled', caret: 'hide' })
    if (next.equals(last)) return next
    last = next
  }
  throw new Error("the page didn't settle: no two screenshots in a row were identical")
}

export async function drawScene(page: Page, scene: Scene): Promise<SceneResult> {
  const ref = manifest.pages.find((p) => p.file === `${scene.name}.html`)
  if (!ref) throw new Error(`${scene.name} is not in reference/manifest.json`)
  const expected = reference(scene.name)
  await page.setViewportSize({ width: ref.width, height: ref.height })
  await page.emulateMedia({ colorScheme: scene.name.endsWith('.dark') ? 'dark' : 'light' })
  await page.clock.setFixedTime(new Date(NOW))
  const served = await serve(page, scene.api, scene.stream)
  await page.goto(`${ORIGIN}${scene.path}`)
  await page.evaluate(() => document.fonts.ready)
  await scene.act?.(page)
  await scene.ready(page)
  const actual = await settled(page)
  expect(served.unanswered, 'requests no fixture answered').toEqual([])
  expect(served.blocked, 'requests that left the app').toEqual([])

  const r = compare(expected, actual)
  const out = join(REPORT_DIR, scene.name)
  mkdirSync(out, { recursive: true })
  writeFileSync(join(out, 'expected.png'), expected)
  writeFileSync(join(out, 'actual.png'), actual)
  writeFileSync(join(out, 'difference.png'), r.image)
  const browser = page.context().browser()?.version() ?? 'unknown'
  const result: SceneResult = {
    name: scene.name, title: ref.title, differing: r.differing, total: r.width * r.height,
    largest: r.largest, sameSize: r.sameSize, boxes: r.boxes, browser: `chromium ${browser}`,
  }
  writeFileSync(join(out, 'result.json'), JSON.stringify(result, null, 1) + '\n')
  return result
}
