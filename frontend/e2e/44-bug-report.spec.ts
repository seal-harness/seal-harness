import type { Page } from '@playwright/test'
import { PNG } from 'pngjs'
import { test, expect } from './fixtures'

/**
 * The bug report: the screenshot path end to end, the request set, and the fit.
 * `getDisplayMedia` is stubbed to a drawn canvas — the browser's own picker cannot
 * be driven — while the canvas, the crop, the PNG, the dialog and the download
 * are all the real ones.
 */

async function stubCapture(page: Page, width = 320, height = 240) {
  await page.addInitScript(({ w, h }) => {
    const canvas = document.createElement('canvas')
    canvas.width = w
    canvas.height = h
    const ctx = canvas.getContext('2d')!
    let frame = 0
    const draw = () => {
      ctx.fillStyle = `hsl(${(frame++ * 23) % 360} 80% 50%)`
      ctx.fillRect(0, 0, w, h)
      requestAnimationFrame(draw)
    }
    draw()
    const stream = canvas.captureStream(15)
    Object.defineProperty(navigator.mediaDevices, 'getDisplayMedia', {
      configurable: true,
      value: async () => stream,
    })
  }, { w: width, h: height })
}

async function pick(page: Page, item: 'Record a video' | 'Screenshot a region') {
  await page.getByRole('button', { name: 'Report a bug' }).click()
  await page.getByRole('button', { name: item }).click()
}

/** Records the URL of every request and websocket frame the page makes. */
async function watchNetwork(page: Page): Promise<{ urls: Set<string> }> {
  const urls = new Set<string>()
  page.on('request', (r) => urls.add(`${r.method()} ${new URL(r.url()).pathname}`))
  await page.route('**/*', (route) => { urls.add(`${route.request().method()} ${new URL(route.request().url()).pathname}`); void route.continue() })
  return { urls }
}

test('takes a screenshot of a region and saves the exact rectangle', async ({ page }) => {
  await page.goto('/')
  await stubCapture(page)
  await page.reload()

  await pick(page, 'Screenshot a region')
  // The frozen-frame overlay: crosshair layer, instruction, Cancel.
  const overlay = page.getByRole('dialog', { name: 'Drag a rectangle. Escape cancels.' })
  await expect(overlay).toBeVisible()
  const img = page.getByAltText(/Frozen screen/)
  await expect(img).toBeVisible()

  const box = (await img.boundingBox())!
  // Drag a 40x30 rectangle in the middle of the frozen frame.
  const sx = box.x + box.width / 4
  const sy = box.y + box.height / 4
  const ex = sx + 40
  const ey = sy + 30
  await page.mouse.move(sx, sy)
  await page.mouse.down()
  await page.mouse.move(ex, ey)
  await page.mouse.up()

  // The report dialog, with the artifact and the metadata rows.
  await expect(page.getByRole('heading', { name: 'Bug report' })).toBeVisible()
  await expect(page.getByText('Nothing was captured.')).toHaveCount(0)
  await expect(page.getByText('Page')).toBeVisible()

  // The "what went wrong" text reaches the copied report.
  await page.getByLabel('What went wrong').fill('the panel jitters while a reply streams')
  await page.context().grantPermissions(['clipboard-read', 'clipboard-write'])
  await page.getByRole('button', { name: 'Copy report' }).click()
  await expect(page.getByRole('button', { name: 'Copy again' })).toBeVisible()
  const copied = await page.evaluate(() => navigator.clipboard.readText())
  expect(copied).toContain('the panel jitters while a reply streams')
  expect(copied).toContain('Page: /')
  // No host, no query, no fragment anywhere in the copied report.
  expect(copied).not.toContain('localhost')
  expect(copied).not.toContain('?')
  expect(copied).not.toContain('#')

  // Save writes the PNG; its pixels are the dragged rectangle in frame pixels.
  const downloading = page.waitForEvent('download')
  await page.getByRole('button', { name: 'Save' }).click()
  const file = await downloading
  expect(file.suggestedFilename()).toMatch(/^seal-screenshot-\d{4}-\d{2}-\d{2}-\d{6}\.png$/)
  const path = await file.path()
  expect(path).toBeTruthy()
  const png = PNG.sync.read((await import('node:fs')).readFileSync(path!))
  // The stub frame is 320x240; the image is shown at its intrinsic size, so the
  // dragged 40x30 CSS pixels are 40x30 frame pixels.
  expect({ w: png.width, h: png.height }).toEqual({ w: 40, h: 30 })
})

test('a screenshot adds no request but the one version read, and no stored key', async ({ page }) => {
  await page.goto('/')
  await stubCapture(page)
  await page.reload()
  const watched = await watchNetwork(page)
  await expect(page.getByRole('button', { name: 'Report a bug' })).toBeVisible()

  const before = await page.evaluate(() => JSON.stringify({ l: { ...localStorage }, s: { ...sessionStorage } }))
  const beforeUrls = new Set(watched.urls)
  await pick(page, 'Screenshot a region')
  await expect(page.getByRole('dialog', { name: 'Drag a rectangle. Escape cancels.' })).toBeVisible()
  const box = (await page.getByAltText(/Frozen screen/).boundingBox())!
  await page.mouse.move(box.x + 40, box.y + 40)
  await page.mouse.down()
  await page.mouse.move(box.x + 80, box.y + 70)
  await page.mouse.up()
  await expect(page.getByRole('heading', { name: 'Bug report' })).toBeVisible()
  await page.getByRole('button', { name: 'Discard' }).click()

  const after = await page.evaluate(() => JSON.stringify({ l: { ...localStorage }, s: { ...sessionStorage } }))
  expect(after).toBe(before)
  // The ONLY api request a report makes is the same-origin version read; the
  // other additions are the page's own (a webfont loaded when the dialog first
  // draws text, and the stream's own client-log line).
  const added = [...watched.urls].filter((u) => !beforeUrls.has(u))
  const api = added.filter((u) => (u.split(' ')[1] ?? '').startsWith('/api/'))
  expect(api.filter((u) => u !== 'POST /api/client-log')).toEqual(['GET /api/version'])
})

test('the bug menu offers both captures and Escape cancels the overlay', async ({ page }) => {
  await page.goto('/')
  await expect(page.getByRole('button', { name: 'Report a bug' })).toBeVisible()
  await page.getByRole('button', { name: 'Report a bug' }).click()
  await expect(page.getByRole('button', { name: 'Record a video' })).toBeVisible()
  await expect(page.getByRole('button', { name: 'Screenshot a region' })).toBeVisible()
  await page.keyboard.press('Escape')
  await expect(page.getByRole('button', { name: 'Screenshot a region' })).toHaveCount(0)
})

for (const width of [1440, 1100, 390]) {
  test(`the bug bar, band and dialog footer fit the window at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 })
    await page.goto('/')
    // A WIDE source (1280x720): the frozen frame and the artifact are wider than
    // the dialog body at 390 px, so `max-width: 100%` is what keeps the dialog
    // from scrolling sideways - a 320 px stub would fit regardless.
    await stubCapture(page, 1280, 720)
    await page.reload()
    await expect(page.getByRole('button', { name: 'Report a bug' })).toBeVisible()
    await pick(page, 'Screenshot a region')
    await expect(page.getByRole('dialog', { name: 'Drag a rectangle. Escape cancels.' })).toBeVisible()
    const box = (await page.getByAltText(/Frozen screen/).boundingBox())!
    // Drag the WHOLE frozen frame, so the artifact is as wide as the source
    // (320 px): at 390 px that is wider than the dialog body and would scroll it
    // sideways without `max-width: 100%`.
    await page.mouse.move(box.x + 1, box.y + 1)
    await page.mouse.down()
    await page.mouse.move(box.x + box.width - 1, box.y + box.height - 1)
    await page.mouse.up()
    await expect(page.getByRole('heading', { name: 'Bug report' })).toBeVisible()

    const out = await page.evaluate(() => {
      const width = document.documentElement.clientWidth
      // The band is not in the DOM on the screenshot path (a screenshot that
      // freezes produces no note); it is exercised in 43-recording.spec.ts.
      const els = [...document.querySelectorAll('.topbar *, .bug-report, .bug-report .dialog-actions > *')]
      return els.flatMap((el) => {
        const r = el.getBoundingClientRect()
        return r.width > 0 && r.right > width + 1 ? [`${el.tagName}.${el.className} ends at ${Math.round(r.right)} of ${width}`] : []
      })
    })
    expect(out).toEqual([])
    // A 1280-px-wide artifact is contained in the dialog body, not scrolled sideways.
    const fit = await page.evaluate(() => {
      const body = document.querySelector('.bug-report .dialog-body') as HTMLElement
      const img = document.querySelector('.bug-artifact') as HTMLImageElement
      return { scroll: body.scrollWidth - body.clientWidth, cw: body.clientWidth, imgW: img.getBoundingClientRect().width, natural: img.naturalWidth }
    })
    expect(fit.natural).toBeGreaterThan(fit.cw) // the source really is wider than the body
    expect(fit.imgW).toBeLessThanOrEqual(fit.cw)
    expect(fit.scroll).toBeLessThanOrEqual(1)
  })
}
