import { test, expect, type BrowserContext, type Page } from '@playwright/test'
import type { Server } from 'node:http'
import { FAKE_MODEL, startFakeOllama } from './fake-ollama'
import { freePort, ownGateway, type OwnGateway } from './lifecycleGateway'

/**
 * A session's mark survives a reload, a gateway RESTART, and is seen by a
 * second client. The restart is what proves the mark is on disk rather than in
 * memory (Done-when 4 names both a reload and a restart), and the second client
 * is what proves every client agrees (also Done-when 4).
 *
 * Runs against a gateway of its own, which it kills and starts again.
 */

test.setTimeout(180_000)

let ollama: { url: string; server: Server }
let gw: OwnGateway
let context: BrowserContext
let page: Page


/** The Recent group's heading, or null when the group has no rows. */
const recentHead = (p: Page) =>
  p.locator('.rail-group').filter({ hasText: 'Recent' })

/** The row for a session, by its wrapper (the split gave it data-session-id). */
const row = (p: Page, id: string) => p.locator(`div.srow[data-session-id="${id}"]`)

/** Marks a session Done through the control, and waits for it to land in Recent. */
async function markDone(p: Page, id: string) {
  const control = row(p, id).getByRole('button', { name: /Session status:/ })
  await control.hover()
  await p.getByRole('button', { name: 'Done', exact: true }).click()
  // The row leaves Active tabs for Recent; the label is the proof it is filed.
  await expect(row(p, id)).toContainText('Done')
  await expect(recentHead(p)).toBeVisible()
}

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

test('a Done mark survives a reload, a gateway restart, and shows in a second client', async () => {
  const created = await (await page.request.post('/api/sessions/new', { data: { provider: 'ollama', model: FAKE_MODEL } })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'hello' } })).ok()).toBe(true)
  await page.goto(`/?session=${id}`)
  await expect(row(page, id)).toBeVisible({ timeout: 20_000 })

  await markDone(page, id)

  // 1. A reload: the mark is still where it was put.
  await page.reload()
  await expect(row(page, id)).toContainText('Done', { timeout: 20_000 })
  await expect(recentHead(page)).toBeVisible()

  // 2. A RESTART: this is what proves the mark is on disk, not in memory.
  await gw.kill()
  await gw.start()
  await page.goto(`/?session=${id}`)
  await expect(row(page, id)).toContainText('Done', { timeout: 30_000 })
  await expect(recentHead(page)).toBeVisible()

  // 3. A second client: same placement, no reload needed on its side.
  const second = await context.newPage()
  await second.goto(`/?session=${id}`)
  await expect(row(second, id)).toContainText('Done', { timeout: 20_000 })
  await expect(recentHead(second)).toBeVisible()
  await second.close()
})

test('a session read and then marked Done shows as idle, not unread', async () => {
  const a = await (await page.request.post('/api/sessions/new', { data: { provider: 'ollama', model: FAKE_MODEL } })).json()
  const b = await (await page.request.post('/api/sessions/new', { data: { provider: 'ollama', model: FAKE_MODEL } })).json()
  for (const sid of [a.session_id, b.session_id]) {
    expect((await page.request.post(`/api/sessions/${sid}/send`, { data: { message: 'hello' } })).ok()).toBe(true)
  }
  // Read `a` to the end, so nothing in it is unseen.
  await page.goto(`/sessions/${a.session_id}`)
  await expect(page.getByRole('heading', { level: 1 })).toBeVisible({ timeout: 20_000 })
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  // Filing it away closes its tab and moves it to Recent; it stays read.
  await markDone(page, a.session_id)
  await page.goto(`/sessions/${b.session_id}`)
  await expect(page.getByRole('heading', { level: 1 })).toBeVisible({ timeout: 20_000 })
  await expect(row(page, a.session_id)).toBeVisible({ timeout: 20_000 })
  await expect(row(page, a.session_id).locator('[aria-label="Idle"]')).toBeVisible()
  await page.reload()
  await expect(row(page, a.session_id).locator('[aria-label="Idle"]')).toBeVisible({ timeout: 20_000 })
})

test('an On hold row carries the control, offering Done and Abandoned only', async () => {
  const created = await (await page.request.post('/api/sessions/new', { data: { provider: 'ollama', model: FAKE_MODEL } })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'park me' } })).ok()).toBe(true)
  await page.goto(`/?session=${id}`)
  await expect(row(page, id)).toBeVisible({ timeout: 20_000 })

  // Park it through the Active tabs control.
  const control = row(page, id).getByRole('button', { name: /Session status:/ })
  await control.hover()
  await page.getByRole('button', { name: 'On hold', exact: true }).click()
  const onHold = page.locator('.rail-group').filter({ hasText: 'On hold' })
  await expect(onHold).toBeVisible({ timeout: 20_000 })
  await expect(row(page, id).getByRole('button', { name: /Session status:/ })).toBeVisible()

  // The same control, and the same drop-down minus the item it already is.
  await row(page, id).getByRole('button', { name: /Session status:/ }).hover()
  const panel = row(page, id).locator('.srow-mark-panel')
  await expect(panel).toBeVisible()
  await expect(panel.locator('.srow-mark-item')).toHaveText(['Done', 'Abandoned'])
})

test('a message brings a Done session back to Active tabs with a tab', async () => {
  const created = await (await page.request.post('/api/sessions/new', { data: { provider: 'ollama', model: FAKE_MODEL } })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'first' } })).ok()).toBe(true)
  await page.goto(`/?session=${id}`)
  await expect(row(page, id)).toBeVisible({ timeout: 20_000 })
  await markDone(page, id)

  // A message is the only way back (there is no Resume control).
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'again' } })).ok()).toBe(true)
  await page.reload()
  const active = page.locator('.rail-group').filter({ hasText: 'Active tabs' })
  await expect(active).toBeVisible({ timeout: 20_000 })
  // Not labelled Done any more, it carries the control again (Active tabs and
  // On hold rows do; Recent rows do not), and it sits before the Recent heading.
  await expect(row(page, id)).not.toContainText('Done')
  await expect(row(page, id).getByRole('button', { name: /Session status:/ })).toBeVisible()
  const inActive = await page.evaluate((sid) => {
    const el = document.querySelector(`div.srow[data-session-id="${sid}"]`)
    if (!el) return false
    let cur: Element | null = el.previousElementSibling
    while (cur && !cur.classList.contains('rail-group')) cur = cur.previousElementSibling
    return cur?.textContent?.startsWith('Active tabs') ?? false
  }, id)
  expect(inActive).toBe(true)
})
