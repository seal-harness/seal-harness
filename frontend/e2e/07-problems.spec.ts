import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'
import { FAKE_MODEL } from './fake-ollama'

// One failed turn, made by the first test, is looked at by the others.
test.describe.configure({ mode: 'serial' })

/** Words only the failed turn's message has; they must never reach a report. */
const PRIVATE = 'zqx-private-words'

let failed: { id: string; before: number } | null = null

/** The server's unresolved count, read directly. */
async function unresolved(page: Page): Promise<number> {
  const body = await (await page.request.get('/api/problems?limit=0')).json()
  return body.counts.unresolved as number
}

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

function theFailure(): { id: string; before: number } {
  if (!failed) throw new Error('the first test makes the failed turn')
  return failed
}

const cardOf = (page: Page, id: string) => page.getByRole('article').filter({ has: page.locator(`a[href="/sessions/${id}"]`) })

test('a failed turn appears on Problems, and the count follows live without a reload', async ({ page }) => {
  const before = await unresolved(page)
  await page.goto('/problems?ui=new')
  const main = page.getByRole('main', { name: 'Problems' })
  const menu = page.getByRole('navigation', { name: 'Main' })
  await expect(menu.getByRole('link', { name: /Problems/ })).toHaveAttribute('aria-current', 'page')
  await expect(main.getByText(new RegExp(`^${before} unresolved`))).toBeVisible()
  let navigations = 0
  page.on('framenavigated', () => navigations++)

  const id = await failTurn(page)
  failed = { id, before }
  await expect.poll(() => unresolved(page), { timeout: 30_000 }).toBeGreaterThan(before)
  const now = await unresolved(page)
  // The menu count and the page follow the problems frame to the server's number; the page is not reloaded.
  await expect(menu.getByRole('img', { name: `${now} unresolved` })).toBeVisible()
  await expect(main.getByText(new RegExp(`^${now} unresolved`))).toBeVisible()
  const card = cardOf(page, id)
  await expect(card.getByRole('heading')).toHaveText('The provider returned an error')
  await expect(card).toContainText('Started in the web app')
  await expect(card).not.toContainText('stand-in model')
  expect(navigations).toBe(0)

  await card.getByRole('link', { name: 'Open session' }).click()
  await expect(page).toHaveURL(new RegExp(`/sessions/${id}`))
})

test('the failed session stays in the Failed group and its head says Failed, also after a reload', async ({ page }) => {
  const { id } = theFailure()
  await page.goto(`/sessions/${id}?ui=new`)
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  await expect(rail.locator('.rail-group', { hasText: 'Failed' })).toBeVisible()
  await expect(rail.getByRole('link', { name: new RegExp(PRIVATE) }).getByRole('img', { name: 'Failed' })).toBeVisible()
  await page.reload()
  await expect(page.locator('.page-head .pill', { hasText: 'Failed' })).toBeVisible()
})

test('Copy report shows only approved fields and copies exactly that', async ({ page, context }) => {
  const { id } = theFailure()
  await context.grantPermissions(['clipboard-read', 'clipboard-write'])
  await page.goto('/problems?ui=new')
  await cardOf(page, id).getByRole('button', { name: 'Copy report' }).click()
  const dialog = page.getByRole('dialog', { name: 'Report for the maintainers' })
  await expect(dialog).toContainText('This is exactly what will be copied.')
  const rows = dialog.getByLabel('Report')
  await expect(rows).toContainText('Seal version')
  await expect(rows).toContainText('provider-error')
  await expect(dialog).toContainText('Left out: names, message text, files, secrets and the session id')
  await dialog.getByRole('button', { name: 'Copy report' }).click()
  await expect(dialog.getByText('Copied', { exact: true })).toBeVisible()
  const copied = await page.evaluate(() => navigator.clipboard.readText())
  const labels = copied.split('\n').map((l) => l.split(':')[0])
  expect(labels.every((l) => ['Seal version', 'Source', 'Provider', 'Cause', 'Cause code', 'Reference', 'Entry', 'Time', 'Happened'].includes(l!))).toBe(true)
  expect(copied).toContain('Source: session')
  expect(copied).toContain('Provider: ollama')
  expect(copied).not.toContain(id)
  expect(copied).not.toContain(PRIVATE)
  expect(copied).not.toContain('stand-in model')
  // The preview showed exactly the copied text.
  const shown = await rows.locator('span').allTextContents()
  const pairs: string[] = []
  for (let i = 0; i < shown.length; i += 2) pairs.push(`${shown[i]}: ${shown[i + 1]}`)
  expect(pairs.join('\n')).toBe(copied)
})

test('the health panel lists the checks and the top bar shows the health summary', async ({ page }) => {
  theFailure()
  await page.goto('/problems?ui=new')
  const button = page.getByRole('button', { name: /^System health: / })
  await expect(button).toBeVisible()
  await button.click()
  await expect(page).toHaveURL(/\/problems\/health/)
  const main = page.getByRole('main', { name: 'System health' })
  for (const label of ['Access', 'Vault', 'Provider', 'Channels', 'Schedules', 'Live updates']) {
    await expect(main.getByLabel(label, { exact: true })).toBeVisible()
  }
  await expect(main.getByLabel('Live updates', { exact: true })).toContainText('Connected.')
  await expect(main).toContainText("Checks can't be run from here yet.")
  await expect(main.getByRole('button', { name: /Run all checks|Reload channels/ })).toHaveCount(0)
})

test('Mark resolved moves the problem to Resolved in every tab; the same failure again is a new problem with a note', async ({ page, context }) => {
  const { id } = theFailure()
  const other = await context.newPage()
  await page.goto('/problems?ui=new')
  await other.goto('/problems?ui=new')
  const card = cardOf(page, id)
  const otherCard = cardOf(other, id)
  await expect(otherCard).toBeVisible()
  const before = await unresolved(page)

  await card.getByRole('button', { name: 'Mark resolved' }).click()
  await expect(card).toHaveCount(0)
  // The other tab follows without a reload.
  await expect(otherCard).toHaveCount(0)
  expect(await unresolved(page)).toBe(before - 1)
  await other.getByRole('button', { name: /^Resolved/ }).click()
  await expect(otherCard).toContainText('Marked resolved at')
  await expect(otherCard.getByRole('button', { name: 'Mark resolved' })).toHaveCount(0)
  await expect(page.getByRole('main', { name: 'Problems' })).not.toContainText("can't be marked resolved")

  const sent = await page.request.post(`/api/sessions/${id}/send`, { data: { message: `fail: ${PRIVATE} once more` } })
  expect(sent.ok()).toBe(true)
  await expect(card).toContainText('Happened again after being resolved at', { timeout: 30_000 })
  await expect(card.getByRole('button', { name: 'Mark resolved' })).toBeVisible()
})

test('a later turn that works resolves the problem by itself, and says so', async ({ page }) => {
  const { id } = theFailure()
  await page.goto('/problems?ui=new')
  const card = cardOf(page, id)
  await expect(card).toBeVisible()
  const sent = await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'summarise the incident again' } })
  expect(sent.ok()).toBe(true)
  await expect(card).toHaveCount(0, { timeout: 30_000 })
  await page.getByRole('button', { name: /^Resolved/ }).click()
  await expect(cardOf(page, id).filter({ hasText: 'Resolved: worked again at' })).toBeVisible()
})
