import { test, expect, type Page } from '@playwright/test'
import { authState } from './passkey'

test.use({ storageState: async ({}, use) => use(authState()) })

const settings = (page: Page) => page.getByRole('main', { name: 'Settings' })

/** Records every request to the settings routes that would change something. */
function writes(page: Page): string[] {
  const seen: string[] = []
  page.on('request', (r) => {
    if (r.method() !== 'GET' && /\/api\/(skills|agents|secrets)/.test(r.url())) seen.push(`${r.method()} ${new URL(r.url()).pathname}`)
  })
  return seen
}

test('the settings menu opens each section by its address', async ({ page }) => {
  await page.goto('/settings?ui=new')
  const menu = page.getByRole('navigation', { name: 'Settings' })
  await expect(menu.locator('[aria-current=page]')).toHaveText('Agents')
  await menu.getByRole('link', { name: 'Skills' }).click()
  await expect(page).toHaveURL(/\/settings\/skills/)
  await expect(menu.locator('[aria-current=page]')).toHaveText('Skills')
  await page.goto('/agents?ui=new')
  await expect(page).toHaveURL(/\/settings\/agents/)
})

test('the agents list shows each agent and a failed load never looks empty', async ({ page }) => {
  const made = await page.request.post('/api/agents', { data: { id: 'e2e-reviewer', provider: 'ollama', model: 'gemma4:31b', system: 'You review changes.', tools: ['FILE_READ'] } })
  expect(made.ok()).toBe(true)
  const changes = writes(page)
  await page.goto('/settings/agents?ui=new')
  const list = settings(page).getByRole('region', { name: 'Agents' })
  await expect(list.getByRole('button', { name: /e2e-reviewer/ })).toContainText('ollama · gemma4:31b')

  let fail = true
  await page.route('**/api/agents', (route) => (fail ? route.fulfill({ status: 500, contentType: 'application/json', body: '{"error":"boom"}' }) : route.continue()))
  await page.reload()
  await expect(list).toContainText('List not loaded')
  await expect(list.getByRole('button')).toHaveCount(0)
  const card = settings(page).getByRole('alert')
  await expect(card).toContainText('Could not load your agents')
  fail = false
  await card.getByRole('button', { name: 'Try again' }).click()
  await expect(list.getByRole('button', { name: /e2e-reviewer/ })).toBeVisible()
  expect(changes).toEqual([])
})
