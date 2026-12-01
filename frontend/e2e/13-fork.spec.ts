import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'

/** A session with one finished turn, made through the API; resolves once the reply is written. */
async function sessionWithReply(page: Page, message: string): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message } })).ok()).toBe(true)
  await expect.poll(async () => {
    const entries = await (await page.request.get(`/api/sessions/${id}/transcript`)).json()
    return (entries as { direction: string }[]).some((e) => e.direction === 'response')
  }).toBe(true)
  return id
}

const transcriptText = async (page: Page, id: string) =>
  JSON.stringify(await (await page.request.get(`/api/sessions/${id}/transcript`)).json())

test('Fork at a reply: a draft with the copied messages; Start fork opens the new session with them and a link back', async ({ page }) => {
  const original = await sessionWithReply(page, 'Cache the provider model list')
  await page.goto(`/sessions/${original}?ui=new`)
  const messages = page.getByRole('region', { name: 'Messages' }).getByRole('article')
  await expect(messages).toHaveCount(2)
  // Nothing is made until the fork starts.
  const before = (await (await page.request.get('/api/sessions')).json()).length as number
  await messages.nth(1).getByRole('button', { name: 'Fork the session at this reply' }).click()

  await expect(page).toHaveURL(new RegExp(`/sessions/${original}/fork/\\d+$`))
  await expect(page.getByRole('heading', { level: 1 })).toHaveText('Fork of Cache the provider model list')
  const copied = page.getByRole('region', { name: 'Copied messages' }).getByRole('article')
  await expect(copied).toHaveCount(2)
  await expect(copied.nth(0)).toContainText('Cache the provider model list')
  expect((await (await page.request.get('/api/sessions')).json()).length).toBe(before)

  await page.getByRole('textbox', { name: 'First message to the fork' }).fill('Try it without a cache')
  await page.getByRole('button', { name: 'Start fork' }).dblclick()

  await expect(page).toHaveURL(/\/sessions\/[^/]+$/)
  const fork = new URL(page.url()).pathname.split('/').pop()!
  expect(fork).not.toBe(original)
  const forkMessages = page.getByRole('region', { name: 'Messages' }).getByRole('article')
  // The copied message and its reply, then the fork's own message.
  await expect(forkMessages.nth(0)).toContainText('Cache the provider model list')
  await expect(forkMessages.nth(1)).toContainText('Received:')
  await expect(forkMessages.nth(2)).toContainText('Try it without a cache')
  // One click and a second one start one fork.
  expect((await (await page.request.get('/api/sessions')).json()).length).toBe(before + 1)

  await page.getByRole('link', { name: 'Forked from Cache the provider model list' }).click()
  await expect(page).toHaveURL(new RegExp(`/sessions/${original}$`))
  await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article')).toHaveCount(2)
  expect(await transcriptText(page, original)).not.toContain('Try it without a cache')
})

test('Cancel leaves the draft without making a session', async ({ page }) => {
  const original = await sessionWithReply(page, 'Write the changelog')
  await page.goto(`/sessions/${original}?ui=new`)
  const before = (await (await page.request.get('/api/sessions')).json()).length as number
  await page.getByRole('button', { name: 'Fork the session at this reply' }).click()
  await page.getByRole('textbox', { name: 'First message to the fork' }).fill('Never sent')
  await page.getByRole('button', { name: 'Cancel' }).click()
  await expect(page).toHaveURL(new RegExp(`/sessions/${original}$`))
  expect((await (await page.request.get('/api/sessions')).json()).length).toBe(before)
})
