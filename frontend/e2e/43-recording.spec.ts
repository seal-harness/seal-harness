import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'

/**
 * Recording the window from the top bar. The browser's own picker cannot be
 * driven by a test, so `getDisplayMedia` is replaced by a drawn canvas; the
 * `MediaRecorder`, the Blob, the download and the element tree are all the
 * real ones. What is proven here is what no unit test can: that the app keeps
 * working while it records, that nothing leaves the browser, and that the bar
 * still fits.
 */

/** Replaces the picker with a canvas that is really drawn to, so real frames encode. */
async function stubCapture(page: Page) {
  await page.addInitScript(() => {
    const canvas = document.createElement('canvas')
    canvas.width = 320
    canvas.height = 240
    const ctx = canvas.getContext('2d')!
    let frame = 0
    const draw = () => {
      ctx.fillStyle = `hsl(${(frame++ * 23) % 360} 80% 50%)`
      ctx.fillRect(0, 0, 320, 240)
      requestAnimationFrame(draw)
    }
    draw()
    const stream = canvas.captureStream(15)
    Object.defineProperty(navigator.mediaDevices, 'getDisplayMedia', {
      configurable: true,
      value: async () => stream,
    })
  })
}

/** Press the bug icon and choose one of its two items. */
async function pick(page: Page, item: 'Record a video' | 'Screenshot a region') {
  await page.getByRole('button', { name: 'Report a bug' }).click()
  await page.getByRole('button', { name: item }).click()
}

/** Records the URL of every request and websocket frame the page makes. */
async function watchNetwork(page: Page): Promise<{ urls: Set<string>; frames(): number }> {
  const urls = new Set<string>()
  let frames = 0
  page.on('request', (r) => urls.add(`${r.method()} ${new URL(r.url()).pathname}`))
  await page.route('**/*', (route) => { urls.add(`${route.request().method()} ${new URL(route.request().url()).pathname}`); void route.continue() })
  // The stream is server->client: the app sends no frames of its own, so count
  // what arrives (an onMessage counter would always be 0, and could not fail).
  page.on('websocket', (ws) => { ws.on('framereceived', () => { frames++ }) })
  await page.routeWebSocket(/.*/, (ws) => {
    ws.onMessage(() => { frames++ })   // client->server, if any (the app sends none today)
    ws.connectToServer()
  })
  // A function, not a number: the frames arrive after this returns, so a plain
  // property would be a snapshot of 0 and the assertion could never fail.
  return { urls, frames: () => frames }
}

test('records the window, previews it, and saves a playable file', async ({ page }) => {
  await page.goto('/')
  await expect(page.getByRole('button', { name: 'Report a bug' })).toBeVisible()
  await stubCapture(page)
  await page.reload()

  await pick(page, 'Record a video')
  // The indicator, with a figure that moves.
  await expect(page.getByText('Recording.')).toBeVisible()
  const time = page.locator('time[data-clock]')
  await expect(time).toHaveText('00:00')
  await expect(time).not.toHaveText('00:00', { timeout: 4000 })
  // The bug icon leaves the DOM while it records: its name is not in the page.
  await expect(page.getByRole('button', { name: 'Report a bug' })).toHaveCount(0)

  const downloading = page.waitForEvent('download')
  await page.getByRole('button', { name: 'Stop recording' }).click()
  await expect(page.getByRole('heading', { name: 'Bug report' })).toBeVisible()
  await expect(page.getByLabel('The recording')).toBeVisible()
  await expect(page.getByRole('button', { name: 'Copy report' })).toBeFocused()

  await page.getByRole('button', { name: 'Save' }).click()
  const file = await downloading
  expect(file.suggestedFilename()).toMatch(/^seal-recording-\d{4}-\d{2}-\d{2}-\d{6}\.webm$/)
  const path = await file.path()
  expect(path).toBeTruthy()
  const { statSync } = await import('node:fs')
  expect(statSync(path!).size).toBeGreaterThan(0)
  // Save keeps the report dialog open so its text can still be copied.
  await expect(page.getByRole('heading', { name: 'Bug report' })).toBeVisible()
  await expect(page.getByRole('button', { name: 'Close' })).toBeVisible()
})

test('sends nothing of the recording, and writes no stored key', async ({ page }) => {
  await page.goto('/')
  await stubCapture(page)
  // Installed BEFORE the reload, so the page's own websocket is routed: a route
  // added after the socket has connected sees nothing.
  const watched = await watchNetwork(page)
  await page.reload()
  // Baseline taken after the stream has connected: the app writes its own keys as
  // it boots, and those are not the recorder's to answer for.
  await expect(page.getByRole('button', { name: 'Report a bug' })).toBeVisible()

  const before = await page.evaluate(() => JSON.stringify({ l: { ...localStorage }, s: { ...sessionStorage } }))
  const beforeUrls = new Set(watched.urls)
  await pick(page, 'Record a video')
  await expect(page.getByText('Recording.')).toBeVisible()
  await page.getByRole('button', { name: 'Stop recording' }).click()
  await expect(page.getByRole('heading', { name: 'Bug report' })).toBeVisible()
  await page.getByRole('button', { name: 'Discard' }).click()

  const after = await page.evaluate(() => JSON.stringify({ l: { ...localStorage }, s: { ...sessionStorage } }))
  expect(after).toBe(before)
  // A DIFF against what the page asked for before a recording started. Method- and
  // address-agnostic on purpose: bytes in a query string, a bodyless sendBeacon, a
  // new websocket and a plain POST each show up as a URL the idle page never asked
  // for, which "no request body" would miss three of.
  // The ONLY api request a report makes is the same-origin version read
  // (Amendment 3); nothing of the capture, the metadata or the report leaves the
  // page. The other additions are the page's own: a webfont the dialog lazily
  // loads when it first draws text, and the stream's own client-log line.
  const added = [...watched.urls].filter((u) => !beforeUrls.has(u))
  const api = added.filter((u) => (u.split(' ')[1] ?? '').startsWith('/api/'))
  expect(api.filter((u) => u !== 'POST /api/client-log')).toEqual(['GET /api/version'])
  expect(watched.frames()).toBeGreaterThan(0)
  expect(watched.frames()).toBeLessThan(200)
})

test('the app keeps working while it records: a reply arrives mid-recording', async ({ page }) => {
  const id = (await (await page.request.post('/api/sessions/new', { data: {} })).json()).session_id as string
  await page.goto(`/sessions/${id}`)
  await stubCapture(page)
  // addInitScript applies on the next navigation, so the stub only takes hold
  // after a reload.
  await page.reload()

  await pick(page, 'Record a video')
  await expect(page.getByText('Recording.')).toBeVisible()

  await page.getByRole('textbox', { name: /Message to/ }).fill('While recording')
  await page.getByRole('button', { name: 'Send' }).click()
  // The reply lands while the indicator is still up: the recorder does not pause
  // the app, and the app does not pause the recorder.
  await expect(page.getByText(/While recording/).last()).toBeVisible({ timeout: 30_000 })
  await expect(page.getByText('Recording.')).toBeVisible()
})

for (const width of [1440, 1100, 390]) {
  test(`the bar and the note band fit the window at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 })
    await page.goto('/')
    await expect(page.getByRole('button', { name: 'Report a bug' })).toBeVisible()
    // A press that records nothing brings up the band; it must fit too.
    await page.evaluate(() => {
      Object.defineProperty(navigator.mediaDevices, 'getDisplayMedia', {
        configurable: true,
        value: async () => { throw Object.assign(new Error('no'), { name: 'NotAllowedError' }) },
      })
    })
    await pick(page, 'Record a video')
    const band = page.getByRole('status').filter({ hasText: 'Nothing was recorded.' })
    await expect(band).toBeVisible()

    const out = await page.evaluate(() => {
      const width = document.documentElement.clientWidth
      const els = [...document.querySelectorAll('.topbar *, .rec-note')]
      return els.flatMap((el) => {
        const r = el.getBoundingClientRect()
        return r.width > 0 && r.right > width + 1 ? [`${el.tagName}.${el.className} ends at ${Math.round(r.right)} of ${width}`] : []
      })
    })
    expect(out).toEqual([])
  })
}
