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

test('the session list shows sessions and opens the one clicked', async ({ page }) => {
  const first = await sessionWithTurn(page, 'Write the release notes')
  await sessionWithTurn(page, 'Fix the flaky cron test')
  await page.goto(`/sessions/${first}?ui=new`)
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  await expect(rail.locator('[aria-current=page]')).toContainText('Write the release notes')
  await rail.getByRole('link', { name: /Fix the flaky cron test/ }).click()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText('Fix the flaky cron test')
  await expect(page).toHaveURL(/\/sessions\//)
})

test('each session keeps its own draft, also after a reload', async ({ page }) => {
  const a = await sessionWithTurn(page, 'Draft session A')
  const b = await sessionWithTurn(page, 'Draft session B')
  await page.goto(`/sessions/${a}?ui=new`)
  await page.getByRole('textbox', { name: /Message to/ }).fill('half a thought')
  await page.getByRole('navigation', { name: 'Sessions' }).getByRole('link', { name: /Draft session B/ }).click()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText('Draft session B')
  await expect(page.getByRole('textbox', { name: /Message to/ })).toHaveValue('')
  await page.goto(`/sessions/${a}`)
  await expect(page.getByRole('textbox', { name: /Message to/ })).toHaveValue('half a thought')
  void b
})

test('Send posts the message once and clears the box', async ({ page }) => {
  const id = await sessionWithTurn(page, 'First message')
  const sends: string[] = []
  page.on('request', (r) => { if (r.url().endsWith('/send')) sends.push(r.postData() ?? '') })
  await page.goto(`/sessions/${id}?ui=new`)
  const box = page.getByRole('textbox', { name: /Message to/ })
  await box.fill('Second message')
  const send = page.getByRole('button', { name: 'Send' })
  await send.click()
  await send.click({ force: true }).catch(() => {})
  await expect(box).toHaveValue('')
  expect(sends).toHaveLength(1)
  expect(JSON.parse(sends[0]!)).toEqual({ message: 'Second message', mode: 'queue' })
  await expect.poll(async () => JSON.stringify(await (await page.request.get(`/api/sessions/${id}/transcript`)).json()))
    .toContain('Second message')
})
