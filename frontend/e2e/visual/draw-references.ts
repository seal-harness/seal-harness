/**
 * Draws the design's reference pages into reference/<platform>/ and rewrites
 * the hash list. The pages live in the design notes, outside this repository:
 *
 *   node e2e/visual/draw-references.ts <design folder>
 *
 * <design folder> holds reference/html, reference/manifest.json and
 * project/seal.css (for example .../frontend/design-next). Only the pages
 * named in reference/manifest.json here are drawn. JavaScript and the
 * network are off, as the design's own screenshot tool has them.
 */
import { createHash } from 'node:crypto'
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { chromium } from 'playwright'
import { CONTEXT, LAUNCH_ARGS } from './browser.ts'

type Page = { file: string; title: string; width: number; height: number }
type Manifest = { design: string; browser: string; pages: Page[] }

const here = dirname(fileURLToPath(import.meta.url))
const designDir = process.argv[2]
if (!designDir) {
  console.error('usage: node e2e/visual/draw-references.ts <design folder>')
  process.exit(2)
}
const html = join(resolve(designDir), 'reference', 'html')
const manifestPath = join(here, 'reference', 'manifest.json')
const manifest = JSON.parse(readFileSync(manifestPath, 'utf8')) as Manifest
const out = join(here, 'reference', process.platform)
mkdirSync(out, { recursive: true })

const browser = await chromium.launch({ args: LAUNCH_ARGS })
const problems: string[] = []
const sums: string[] = []
for (const it of manifest.pages) {
  const ctx = await browser.newContext({ ...CONTEXT, viewport: { width: it.width, height: it.height }, javaScriptEnabled: false })
  const page = await ctx.newPage()
  await page.route('**/*', (r) => {
    if (r.request().url().startsWith('file://')) return r.continue()
    problems.push(`${it.file}: blocked ${r.request().url()}`)
    return r.abort()
  })
  page.on('requestfailed', (r) => problems.push(`${it.file}: failed ${r.url()}`))
  await page.goto(pathToFileURL(join(html, it.file)).href, { waitUntil: 'load' })
  const fonts = await page.evaluate(async () => {
    await document.fonts.ready
    return [...document.fonts].filter((f) => f.status === 'loaded').map((f) => f.family.replace(/["']/g, ''))
  })
  if (!fonts.includes('Geist')) problems.push(`${it.file}: Geist not loaded`)
  const png = it.file.replace(/\.html$/, '.png')
  const shot = await page.screenshot({ path: join(out, png), animations: 'disabled' })
  sums.push(`${createHash('sha256').update(shot).digest('hex')}  ${png}`)
  await ctx.close()
}
writeFileSync(join(out, 'SHA256SUMS'), sums.sort((a, b) => a.slice(66).localeCompare(b.slice(66))).join('\n') + '\n')
const version = browser.version()
await browser.close()
console.log(`${manifest.pages.length} references, chromium ${version}, ${problems.length} problems`)
if (version !== manifest.browser.replace(/^chromium /, '')) console.log(`  note: the manifest names ${manifest.browser}`)
problems.forEach((p) => console.log('  ' + p))
process.exit(problems.length ? 1 : 0)
