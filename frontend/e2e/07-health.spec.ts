import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'
import { FAKE_MODEL } from './fake-ollama'

/** Words only the failed turn's message has. */
const PRIVATE = 'zqx-private-words'

/**
 * Makes a session whose one turn fails: the stand-in model answers `fail:`
 * with an HTTP error. The provider is named, as an earlier test changes the
 * default.
 */
async function failTurn(page: Page): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: { provider: 'ollama', model: FAKE_MODEL } })).json()
  const id = created.session_id as string
  const sent = await page.request.post(`/api/sessions/${id}/send`, { data: { message: `fail: ${PRIVATE} summarise the incident` } })
  expect(sent.ok()).toBe(true)
  return id
}

test('a failed session is marked Failed in Active tabs live and its head says Failed, also after a reload', async ({ page }) => {
  await page.goto('/?ui=new')
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  await expect(rail).toBeVisible()
  const id = await failTurn(page)
  // The open page follows without a reload.
  await expect(rail.getByRole('link', { name: new RegExp(PRIVATE) }).getByRole('img', { name: 'Failed' })).toBeVisible({ timeout: 30_000 })
  await page.goto(`/sessions/${id}?ui=new`)
  await expect(rail.locator('.rail-group', { hasText: 'Active tabs' })).toBeVisible()
  await expect(rail.getByRole('link', { name: new RegExp(PRIVATE) }).getByRole('img', { name: 'Failed' })).toBeVisible()
  await page.reload()
  await expect(page.locator('.page-head .pill', { hasText: 'Failed' })).toBeVisible()
})

test('the status page lists the checks and the top bar shows the health summary', async ({ page }) => {
  await page.goto('/?ui=new')
  const health = page.getByRole('link', { name: /^System health: / })
  await expect(health).toBeVisible()
  await expect(health).toHaveAttribute('href', '/health')
  await health.click()
  await expect(page).toHaveURL(/\/health(\?|$)/)
  const main = page.getByRole('main', { name: 'System health' })
  for (const label of ['Access', 'Vault', 'Provider', 'Channels', 'Schedules', 'Live updates']) {
    await expect(main.getByLabel(label, { exact: true })).toBeVisible()
  }
  await expect(main.getByLabel('Live updates', { exact: true })).toContainText('Connected.')
  await expect(main).toContainText("Checks can't be run from here yet.")
  await expect(main.getByRole('button', { name: /Run all checks|Reload channels/ })).toHaveCount(0)
})
