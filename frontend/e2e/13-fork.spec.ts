import type { Page } from '@playwright/test'
import { chooseDetail, test, expect } from './fixtures'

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
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const messages = page.getByRole('region', { name: 'Messages' }).getByRole('article')
  await expect(messages).toHaveCount(2)
  // Nothing is made until the fork starts.
  const before = (await (await page.request.get('/api/sessions')).json()).length as number
  await messages.nth(1).getByRole('link', { name: 'Branch session from here' }).click()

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
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const before = (await (await page.request.get('/api/sessions')).json()).length as number
  await page.getByRole('link', { name: 'Branch session from here' }).last().click()
  await page.getByRole('textbox', { name: 'First message to the fork' }).fill('Never sent')
  await page.getByRole('button', { name: 'Cancel' }).click()
  await expect(page).toHaveURL(new RegExp(`/sessions/${original}$`))
  expect((await (await page.request.get('/api/sessions')).json()).length).toBe(before)
})

test('Branch at a step: the fork copies the turn up to that step and its result', async ({ page }) => {
  const original = await sessionWithReply(page, 'tool: look around')
  await page.goto(`/sessions/${original}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const t = page.getByRole('region', { name: 'Messages' })
  // Wait for the whole turn: the reply after the steps.
  await expect(t.getByRole('article').filter({ hasText: 'Tools used.' })).toHaveCount(1)
  // At position 3 the steps row is already open, so this closes and reopens it.
  const stepsToggle = t.getByRole('button', { name: /2 steps/ })
  await stepsToggle.click()
  await expect(stepsToggle).toHaveAttribute('aria-expanded', 'false')
  await stepsToggle.click()
  const step = t.getByRole('listitem').filter({ hasText: 'NO_SUCH_TOOL' })
  await step.getByRole('link', { name: 'Branch session from here' }).click()

  await expect(page).toHaveURL(new RegExp(`/sessions/${original}/fork/\\d+$`))
  await expect(page.getByRole('note')).toContainText('That point is the step NO_SUCH_TOOL')
  const copied = page.getByRole('region', { name: 'Copied messages' })
  await expect(copied.getByRole('article', { name: /2 steps, 1 failed/ })).toHaveCount(1)
  await expect(copied).not.toContainText('Tools used.')

  await page.getByRole('textbox', { name: 'First message to the fork' }).fill('Try the other tool instead')
  await page.getByRole('button', { name: 'Start fork' }).click()
  await expect(page).toHaveURL(/\/sessions\/[^/]+$/)
  const fork = new URL(page.url()).pathname.split('/').pop()!
  expect(fork).not.toBe(original)
  await expect.poll(() => transcriptText(page, fork)).toContain('Try the other tool instead')
  expect(await transcriptText(page, fork)).toContain('NO_SUCH_TOOL')
})

test('A fork of a long session opens at its end, where the fork starts', async ({ page }) => {
  const original = await sessionWithReply(page, Array.from({ length: 120 }, (_, i) => `Line ${i}`).join('\n\n'))
  await page.goto(`/sessions/${original}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await page.getByRole('link', { name: 'Branch session from here' }).last().click()
  await expect(page.getByRole('separator', { name: 'The fork starts here' })).toBeInViewport()
  await expect(page.getByRole('note')).toBeInViewport()
})
