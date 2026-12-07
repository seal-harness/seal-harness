import type { Page } from '@playwright/test'
import { FAKE_MODEL } from './fake-ollama'
import { chooseDetail, test, expect } from './fixtures'

/**
 * What the transcript shows besides the conversation: a model change as a
 * small note, a loaded skill as its own row, a question answered over
 * several lines, and the date on messages from an earlier day.
 */

const transcript = (page: Page) => page.getByRole('region', { name: 'Messages' })
const box = (page: Page) => page.getByRole('textbox', { name: /Message to/ })

/** A session with one finished turn, made through the API. */
async function sessionWithTurn(page: Page, message: string, model?: string): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: model ? { provider: 'ollama', model } : {} })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message } })).ok()).toBe(true)
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/state`)).json()).turn, { timeout: 30_000 }).toBeNull()
  return id
}

test('a model change is a small note after the failed turn, not an empty reply, and offers no fork', async ({ page }) => {
  const id = await sessionWithTurn(page, `fail: model note ${Date.now()}`, 'other-model')
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const t = transcript(page)
  await expect(t.getByRole('button', { name: 'Send again' })).toBeVisible()
  await page.locator('.composer').getByRole('combobox', { name: 'Model' }).selectOption(FAKE_MODEL)

  const note = t.getByRole('article', { name: `Model changed to ${FAKE_MODEL} (ollama)` })
  await expect(note).toBeVisible()
  await expect(t).not.toContainText('(empty response)')
  await expect(note.getByRole('link', { name: 'Branch session from here' })).toHaveCount(0)
  // The failure keeps its message: Send again still puts it back.
  await expect(t.getByRole('button', { name: 'Send again' })).toBeVisible()

  // It is kept: after a reload the note is still there, last.
  await page.reload()
  await expect(note).toBeVisible()
  await expect(t.locator('[data-scroll-key]').last()).toHaveClass(/msg-note/)
  await expect(t).not.toContainText('(empty response)')
})

test('a provider set up elsewhere is offered by the model picker of an open session without reloading', async ({ page }) => {
  const openai = process.env.SEAL_E2E_OPENAI_URL
  if (!openai) throw new Error('SEAL_E2E_OPENAI_URL is not set; run through playwright test')
  const id = await sessionWithTurn(page, `Picker ${Date.now()}`)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const picker = page.locator('.composer').getByRole('combobox', { name: 'Model' })
  await expect(picker.locator('option', { hasText: FAKE_MODEL })).toHaveCount(1)
  const name = `picker-${Date.now().toString(36)}`
  const made = await page.request.post('/api/providers', {
    data: { name, type: 'openai-compatible', base_url: openai, api_key: 'good-key', default_model: 'mock-picked', models: ['mock-picked'] },
  })
  expect(made.status()).toBe(201)
  // The new provider is offered in the Provider list; its models follow once it is chosen.
  await expect(page.locator('.composer').getByRole('combobox', { name: 'Provider' }).locator('option', { hasText: name })).toHaveCount(1)
})

test('a stop with nothing running is a small note, kept after a reload, and changes no reply', async ({ page }) => {
  const id = await sessionWithTurn(page, `Stop note ${Date.now()}`)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const t = transcript(page)
  // Your message and the reply.
  await expect(t.getByRole('link', { name: 'Branch session from here' })).toHaveCount(2)
  await box(page).fill('/stop')
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  const note = t.getByRole('article', { name: 'Stopped. Nothing was running.' })
  await expect(note).toBeVisible()
  await page.reload()
  await expect(note).toBeVisible()
  await expect(t).not.toContainText('(empty response)')
  await expect(note.getByRole('link', { name: 'Branch session from here' })).toHaveCount(0)
  await expect(t.getByRole('link', { name: 'Branch session from here' })).toHaveCount(2)
})

test('a loaded skill is its own row, named, and opens to the skill', async ({ page }) => {
  const skill = `e2e-notes-${Date.now()}`
  expect((await page.request.post('/api/skills', { data: { id: skill, group: null, description: 'Notes for the test', body: '# Notes\n\nWrite tidy notes.' } })).ok()).toBe(true)
  const id = await sessionWithTurn(page, 'hello')
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await box(page).fill(`/skill load ${skill}`)
  await page.getByRole('button', { name: 'Send', exact: true }).click()

  const row = transcript(page).getByRole('group', { name: `Skill ${skill}` })
  await expect(row).toBeVisible()
  await expect(row).toContainText('Notes for the test')
  // At position 3 a loaded skill's body is already open, so the toggle is exercised the other
  // way: close it, assert the body is really gone, then reopen — which still proves it works.
  const skillToggle = row.getByRole('button', { name: new RegExp(`Skill ${skill}`) })
  await expect(skillToggle).toHaveAttribute('aria-expanded', 'true')
  await expect(row.locator('pre')).toContainText('Write tidy notes.')
  await skillToggle.click()
  await expect(skillToggle).toHaveAttribute('aria-expanded', 'false')
  await expect(row.locator('pre')).toHaveCount(0)
  await skillToggle.click()
  await expect(row.locator('pre')).toContainText('Write tidy notes.')
})

test('an answer to a question can run over several lines: Shift+Enter starts a line, Enter sends', async ({ page }) => {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'ask: Which steps?' } })).ok()).toBe(true)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const field = page.getByRole('textbox', { name: 'Your answer' })
  await field.click()
  await page.keyboard.type('first step')
  await page.keyboard.press('Shift+Enter')
  await page.keyboard.type('second step')
  await expect(field).toHaveValue('first step\nsecond step')
  await page.keyboard.press('Enter')
  await expect(field).toBeHidden()
  await expect.poll(async () => JSON.stringify(await (await page.request.get(`/api/sessions/${id}/transcript`)).json()), { timeout: 15_000 })
    .toContain('first step\\nsecond step')
})

test('messages from an earlier day show their date, not only the time', async ({ page }) => {
  const id = await sessionWithTurn(page, `Dated ${Date.now()}`)
  // Open the page two days later.
  await page.clock.setFixedTime(new Date(Date.now() + 2 * 24 * 3600 * 1000))
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const first = transcript(page).getByRole('article').first()
  // The first row is a message of the reader's own, so its time is on the line at its end.
  await expect(first.locator('.msg-foot time')).toHaveText(/^\d{4}-\d\d-\d\d \d\d:\d\d$/)
})
