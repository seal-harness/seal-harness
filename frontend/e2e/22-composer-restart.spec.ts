import { test, expect, type BrowserContext, type Page } from '@playwright/test'
import type { Server } from 'node:http'
import { FAKE_MODEL, startFakeOllama } from './fake-ollama'
import { freePort, ownGateway, type OwnGateway } from './lifecycleGateway'
import { openSession } from './sameFacts'

/**
 * A question open when the gateway restarts is gone from it, but the page
 * still shows it from the transcript, and a choice answers it as a message.
 * Runs against a gateway of its own, which it kills and starts again.
 */

test.setTimeout(180_000)
test.describe.configure({ mode: 'default' })

let ollama: { url: string; server: Server }
let gw: OwnGateway
let context: BrowserContext
let page: Page

test.beforeAll(async ({ browser }) => {
  ollama = await startFakeOllama()
  gw = await ownGateway(await freePort(), { access: 'none', ollama: ollama.url })
  await gw.start()
  context = await browser.newContext({ baseURL: gw.url })
  page = await context.newPage()
  // First-run setup without a passkey: a vault and the Ollama stand-in.
  await page.goto('/')
  await page.getByRole('button', { name: 'Create vault' }).click({ timeout: 30_000 })
  await page.getByRole('radio', { name: /^ollama \(local\)/i }).check({ timeout: 30_000 })
  await page.getByRole('button', { name: 'Use Ollama (local) and test' }).click()
  await expect(page.getByText('Connected to Ollama (local)')).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Continue', exact: true }).click()
  // Two optional steps follow: the machine step, then the repository step.
  await expect(page.getByRole('heading', { level: 1, name: 'Add a machine' })).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Not now' }).click()
  await expect(page.getByRole('heading', { level: 1, name: 'Add a repository' })).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Not now' }).click()
  await page.getByRole('button', { name: 'Open Seal without sending' }).click()
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })
})

test.afterAll(async () => {
  await context?.close()
  await gw?.dispose()
  ollama?.server.close()
})

test('a question cut off by a restart is still shown, and a choice answers it as a message', async () => {
  const created = await (await page.request.post('/api/sessions/new', { data: { provider: 'ollama', model: FAKE_MODEL } })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'ask: Proceed? | Yes | No' } })).ok()).toBe(true)
  await expect.poll(async () => JSON.stringify(await (await page.request.get(`/api/sessions/${id}/questions`)).json()), { timeout: 30_000 })
    .toContain('Proceed?')
  await gw.kill()
  await gw.start()
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/state`)).json()).turn, { timeout: 30_000 }).toBeNull()
  expect(await (await page.request.get(`/api/sessions/${id}/questions`)).json()).toEqual([])

  await openSession(page, id)
  const card = page.getByRole('region', { name: 'Question' })
  await expect(card).toContainText('Proceed?')
  await expect(card).toContainText('Seal restarted while this question was open.')
  // It waits for a person; nothing failed.
  await expect(page.locator('.page-head .pill')).toHaveText('Waiting for you')
  await expect(page.locator('.srow.is-active [aria-label="Needs you"]')).toBeVisible()
  await expect(page.getByRole('article', { name: 'Turn failed' })).toHaveCount(0)
  // The box is not held up by it.
  await expect(page.locator('.composer')).not.toContainText('Answer the question above first.')
  await card.getByRole('button', { name: 'Yes' }).click()
  await expect(card).toHaveCount(0, { timeout: 20_000 })
  await expect(page.locator('section.transcript article').filter({ hasText: /Received: (\[web\] )?Yes/ })).toHaveCount(1, { timeout: 20_000 })
})
