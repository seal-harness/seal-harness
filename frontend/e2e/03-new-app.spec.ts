import { test, expect, type Page } from '@playwright/test'
import { authState } from './passkey'

test.use({ storageState: async ({}, use) => use(authState()) })

/** A session with one finished turn, made through the API. */
async function sessionWithTurn(page: Page, message: string): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  const sent = await page.request.post(`/api/sessions/${id}/send`, { data: { message } })
  expect(sent.ok()).toBe(true)
  return id
}

test('a session opens by its address and shows its title', async ({ page }) => {
  const id = await sessionWithTurn(page, 'Cache the provider model list')
  await page.goto(`/sessions/${id}?ui=new`)
  await expect(page.getByRole('heading', { level: 1 })).toHaveText('Cache the provider model list')
})
