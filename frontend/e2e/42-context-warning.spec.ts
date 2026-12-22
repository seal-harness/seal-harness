import { expect, test, type BrowserContext, type Page } from '@playwright/test'
import { mkdir, writeFile } from 'node:fs/promises'
import type { Server } from 'node:http'
import { join } from 'node:path'
import { startFakeOllama } from './fake-ollama'
import { freePort, ownGateway, type OwnGateway } from './lifecycleGateway'

/**
 * The context-warning threshold, end to end: set a low value through the
 * settings route, run a turn whose reported usage crosses it, and see exactly
 * one line Seal said — then none on the next turn.
 *
 * The model id is deliberately `llama3-e2e`: it matches the `llama3` prefix in
 * the context-window table, so the window is a known 8192 tokens. The fake's
 * default model (`fake:latest`) matches no prefix, so its window is 0 and the
 * warning is correctly never considered — a spec written against it would pass
 * for the wrong reason.
 */
test.setTimeout(240_000)
test.describe.configure({ mode: 'serial' })

let ollama: { url: string; server: Server }
let gw: OwnGateway
let context: BrowserContext
let page: Page

const THRESHOLD = 10
// The window `llama3-e2e` gets from the context-window table is 8192, so 10%
// is 820 and 2000 reported tokens is comfortably above it.
const USAGE = { prompt: 2000, eval: 0 }

test.beforeAll(async ({ browser }) => {
  // 'test.setTimeout' does not reach a 'beforeAll' hook here, so the vault +
  // provider setup needs its own budget.
  test.setTimeout(240_000)
  ollama = await startFakeOllama(0, 15, USAGE)
  gw = await ownGateway(await freePort(), { access: 'none', ollama: ollama.url })
  await gw.start()
  context = await browser.newContext({ baseURL: gw.url })
  page = await context.newPage()
  await page.goto('/')
  await page.getByRole('button', { name: 'Create vault' }).click({ timeout: 30_000 })
  await page.getByRole('radio', { name: /^ollama \(local\)/i }).check({ timeout: 30_000 })
  // Provider and Connect are one page now: choose Ollama, then save and test.
  await page.getByRole('button', { name: 'Use Ollama (local) and test' }).click()
  await expect(page.getByText('Connected to Ollama (local)')).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Finish setup' }).click()
  // Setup gained a fourth step (add a repository); Not now is its way past.
  await page.getByRole('button', { name: 'Not now' }).click()
  await page.getByRole('button', { name: 'Open Seal without sending' }).click()
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })
})

test.afterAll(async () => {
  await context?.close()
  await gw?.dispose()
  ollama?.server.close()
})

test('the Context page shows the threshold in effect, its range and its default', async () => {
  await page.goto('/settings/context')
  await expect(page.getByLabel(/Warn at/)).toHaveValue('80')
  await expect(page.getByText('From 1 to 100 percent. Default 80 percent.')).toBeVisible()
  // The only place a person learns the warning fires once per session.
  await expect(page.getByText(/once per session/)).toBeVisible()
})

test('a threshold set here is refused when out of range, and saved when in range', async () => {
  await page.goto('/settings/context')
  const field = page.getByLabel(/Warn at/)
  await field.fill('101')
  await expect(page.getByText('Warn at is a whole number of percent from 1 to 100.')).toBeVisible()
  await expect(page.getByRole('button', { name: 'Save changes' })).toBeDisabled()

  await field.fill(String(THRESHOLD))
  await page.getByRole('button', { name: 'Save changes' }).click()
  await expect(page.getByRole('status')).toHaveText(/^Saved/)
  // Reload: the change is in the file, not just in this tab.
  await page.goto('/settings/context')
  await expect(page.getByLabel(/Warn at/)).toHaveValue(String(THRESHOLD))
})

test('a turn past the threshold says so once, and only once', async () => {
  // The frames the gateway actually sent that carry the warning. The page shows
  // one line either way — it de-duplicates notices by id (core/stream/reduce.ts),
  // and the gateway reuses one id per session — so the rendered rows cannot tell
  // "no second warning" from "second warning dropped". Count the wire.
  const sent: string[] = []
  page.on('websocket', (ws) => ws.on('framereceived', (f) => {
    const text = String(f.payload)
    if (text.includes("of the model's context window")) sent.push(text)
  }))

  // Both fields: naming only the model leaves the provider on the config
  // default, and the turn then fails as provider-unresolved instead of
  // reaching the stand-in.
  const id = (await (await page.request.post('/api/sessions/new', {
    data: { provider: 'ollama', model: 'llama3-e2e' },
  })).json()).session_id as string
  // This spec tests the turn-end context warning, not the first-truncation
  // prompt: mark the session as already asked so the turn is not paused.
  const markerDir = join(gw.home, 'state', 'sessions', id)
  await mkdir(markerDir, { recursive: true })
  await writeFile(join(markerDir, 'context-truncation-prompted'), '')
  await page.goto(`/sessions/${id}`)

  // The session's own model decides the window; if it did not take, the
  // warning is never considered and this test would pass for the wrong reason.
  // GET /api/sessions answers a bare array.
  const info = await (await page.request.get('/api/sessions')).json() as { id: string; model: string }[]
  expect(info.find((s) => s.id === id)?.model).toBe('llama3-e2e')

  const box = page.getByRole('textbox', { name: /Message to/ })
  await box.fill('hello')
  await page.getByRole('button', { name: 'Send', exact: true }).click()

  const warning = page.getByText(/of the model's context window/)
  await expect(warning).toHaveCount(1, { timeout: 30_000 })
  await expect(warning).toContainText('Start a new session when you can')
  expect(sent).toHaveLength(1)

  // A second turn at the same size adds nothing: the warning is once per session.
  await box.fill('hello again')
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  // Wait for that turn to END first: its end is when a warning would arrive, so
  // asserting before then would pass before the thing under test could happen.
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/state`)).json()).turn, { timeout: 60_000 }).toBeNull()
  await expect(page.getByText(/of the model's context window/)).toHaveCount(1)
  // And nothing warned twice over the wire, where a duplicate would still show.
  expect(sent).toHaveLength(1)
})
