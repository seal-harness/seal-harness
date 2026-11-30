import { test, expect, type Page } from '@playwright/test'
import { authState } from './passkey'

test.use({ storageState: async ({}, use) => use(authState()) })

const automation = (page: Page) => page.getByRole('main', { name: 'Automation' })

test('the automation menu opens schedules and channels by their address', async ({ page }) => {
  await page.goto('/automation?ui=new')
  const menu = page.getByRole('navigation', { name: 'Automation' })
  await expect(menu.locator('[aria-current=page]')).toHaveText('Schedules')
  await menu.getByRole('link', { name: 'Channels' }).click()
  await expect(page).toHaveURL(/\/automation\/channels/)
  await expect(menu.locator('[aria-current=page]')).toHaveText('Channels')
  await page.goto('/cron?ui=new')
  await expect(page).toHaveURL(/\/automation\/schedules/)
  await expect(automation(page)).toBeVisible()
})

/** Records every request to the automation routes that would change something. */
function writes(page: Page): string[] {
  const seen: string[] = []
  page.on('request', (r) => {
    if (r.method() !== 'GET' && /\/api\/(cron|channels)/.test(r.url())) seen.push(`${r.method()} ${new URL(r.url()).pathname}`)
  })
  return seen
}

/** A schedule made through the API; returns its id. */
async function schedule(page: Page, name: string, extra: Record<string, unknown> = {}): Promise<string> {
  const made = await page.request.post('/api/cron', { data: { name, schedule: '0 3 * * *', prompt: 'Check the dependencies for new releases.', ...extra } })
  expect(made.ok()).toBe(true)
  return ((await made.json()) as { id: string }).id
}

test('schedules are listed in plain words, open with their figures, and a failed load never looks empty', async ({ page }) => {
  await schedule(page, 'e2e-nightly', { enabled: true, timezone: 'Europe/Berlin' })
  await schedule(page, 'e2e-weekly', { schedule: '0 8 * * 1' })
  const changes = writes(page)
  await page.goto('/automation/schedules?ui=new')
  const list = automation(page).getByRole('region', { name: 'Schedules' })
  await expect(list.getByRole('button', { name: /e2e-nightly/ })).toContainText('On')
  await expect(list.getByRole('button', { name: /e2e-nightly/ })).toContainText('Every day at 03:00')
  await expect(list.getByRole('button', { name: /e2e-weekly/ })).toContainText('Off')
  await expect(list.getByRole('button', { name: /e2e-weekly/ })).toContainText('Every Monday at 08:00')
  await list.getByRole('button', { name: /e2e-nightly/ }).click()
  await expect(automation(page).getByRole('heading', { name: 'e2e-nightly' })).toBeVisible()
  await expect(page.getByLabel('Message to the agent')).toHaveValue('Check the dependencies for new releases.')
  await expect(automation(page)).toContainText('Every day at 03:00, Europe/Berlin')
  await expect(automation(page)).toContainText(/Next run(Today|Tomorrow) \d\d:\d\d/)

  let fail = true
  await page.route('**/api/cron', (route) => (fail ? route.fulfill({ status: 500, contentType: 'application/json', body: '{"error":"boom"}' }) : route.continue()))
  await page.reload()
  await expect(list).toContainText('List not loaded')
  await expect(list.getByRole('button')).toHaveCount(0)
  const card = automation(page).getByRole('alert')
  await expect(card).toContainText('Could not load your schedules')
  fail = false
  await card.getByRole('button', { name: 'Try again' }).click()
  await expect(list.getByRole('button', { name: /e2e-nightly/ })).toBeVisible()
  expect(changes).toEqual([])
})
