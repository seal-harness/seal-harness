import { test, expect, type BrowserContext, type Page } from '@playwright/test'
import type { Server } from 'node:http'
import { startFakeOllama } from './fake-ollama'
import { freePort, ownGateway, type OwnGateway } from './lifecycleGateway'

/**
 * Pages that stay open keep up with what the gateway sees, without being
 * reloaded and without reading again on a timer: a schedule's runs, and
 * whether Ollama answers. Runs against a gateway of its own, as a schedule
 * that runs every minute makes sessions, and its Ollama stand-in is stopped.
 */

// The scheduler wakes just after each whole minute, so a run comes within one.
test.setTimeout(240_000)
test.describe.configure({ mode: 'serial' })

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

test('a schedule left open shows its runs as they happen', async () => {
  const made = await page.request.post('/api/cron', { data: { name: 'e2e-every-minute', schedule: '* * * * *', prompt: 'Say hello.', enabled: true } })
  expect(made.ok()).toBe(true)
  const id = (await made.json()).id as string
  try {
    let reloaded = false
    page.on('load', () => { reloaded = true })
    await page.goto('/automation/schedules')
    reloaded = false
    const main = page.getByRole('main', { name: 'Automation' })
    await main.getByRole('region', { name: 'Schedules' }).getByRole('button', { name: /e2e-every-minute/ }).click()
    const figure = (label: string) => main.locator('.kv > span', { hasText: new RegExp(`^${label}$`) }).locator('xpath=following-sibling::span[1]')
    await expect(figure('Runs')).toHaveText('0')
    await expect(figure('Last run')).toHaveText('Not run yet')
    await expect(figure('Runs')).toHaveText('1', { timeout: 180_000 })
    await expect(figure('Last run')).not.toHaveText('Not run yet')
    expect(reloaded).toBe(false)
  } finally {
    await page.request.delete(`/api/cron/${id}`)
  }
})

test('an open Providers page shows Ollama stopping without being reloaded', async () => {
  await page.goto('/settings/providers')
  const settings = page.getByRole('main', { name: 'Settings' })
  const row = settings.getByRole('region', { name: 'Providers' }).getByRole('button', { name: /Ollama \(local\)/ })
  await expect(row).toContainText('Running')
  let reloaded = false
  page.on('load', () => { reloaded = true })
  // Nothing answers at Ollama's address any more.
  ollama.server.close()
  ollama.server.closeAllConnections()
  // The gateway asks Ollama again once its answer is half a minute old.
  await expect(row).toContainText('Not running', { timeout: 75_000 })
  expect(reloaded).toBe(false)
})
