import type { Page } from '@playwright/test'
import { FAKE_MODEL } from './fake-ollama'
import { chooseDetail, test, expect } from './fixtures'

/**
 * The session page's head, message box and status bar: commands and their
 * output, the title, the session id, the model, a message sent while a turn
 * runs, the running tool, and cancelling a question.
 */

/** A session with one finished turn, made through the API. */
async function sessionWithReply(page: Page, message: string, model?: string): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: model ? { provider: 'ollama', model } : {} })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message } })).ok()).toBe(true)
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/state`)).json()).turn, { timeout: 30_000 }).toBeNull()
  return id
}

const listed = async (page: Page, id: string) =>
  ((await (await page.request.get('/api/sessions')).json()) as { id: string; description: string | null; model: string }[]).find((s) => s.id === id)

const box = (page: Page) => page.getByRole('textbox', { name: /Message to/ })

test('arriving at a session puts the cursor in its message box', async ({ page }) => {
  const id = await sessionWithReply(page, `Focus ${Date.now()}`)
  await page.goto(`/sessions/${id}`)
  // No position is chosen here on purpose: choosing one clicks a button, which moves focus.
  // The claim is about arriving, so the page is left exactly as it arrives.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await expect(box(page)).toBeFocused()
})

test('/help shows its output on the page, not saved; Dismiss removes it', async ({ page }) => {
  const id = await sessionWithReply(page, `Help ${Date.now()}`)
  await page.goto(`/sessions/${id}`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await box(page).fill('/help')
  await expect(page.locator('.composer')).toContainText('Runs as a command')
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  const output = page.getByRole('region', { name: 'Output of /help' })
  await expect(output).toContainText('Not saved')
  await expect(output.locator('pre')).not.toBeEmpty()
  await expect(box(page)).toHaveValue('')
  // Nothing of it is in the transcript.
  const entries = JSON.stringify(await (await page.request.get(`/api/sessions/${id}/transcript`)).json())
  expect(entries).not.toContain('/help')
  await output.getByRole('button', { name: 'Dismiss' }).click()
  await expect(output).toHaveCount(0)
})

test('/new opens the session it started', async ({ page }) => {
  const id = await sessionWithReply(page, `New from here ${Date.now()}`)
  await page.goto(`/sessions/${id}`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await box(page).fill('/new')
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  await expect(page).not.toHaveURL(new RegExp(`/sessions/${id}`))
  await expect(page).toHaveURL(/\/sessions\/[^/?]+/)
  await expect(box(page)).toBeVisible()
})

test('the title is renamed in the page head: Enter saves, Esc cancels, empty clears', async ({ page }) => {
  const first = `Rename me ${Date.now()}`
  const id = await sessionWithReply(page, first)
  await page.goto(`/sessions/${id}`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const heading = page.getByRole('heading', { level: 1 })
  await expect(heading).toHaveText(first)
  await heading.getByRole('button').click()
  const field = page.getByRole('textbox', { name: 'Session title' })
  await expect(field).toBeFocused()
  await field.fill('Better title')
  await field.press('Enter')
  await expect(heading).toHaveText('Better title')
  await expect.poll(async () => (await listed(page, id))?.description).toBe('Better title')
  // Esc leaves it as it was.
  await heading.getByRole('button').click()
  await field.fill('Not this')
  await field.press('Escape')
  await expect(heading).toHaveText('Better title')
  expect((await listed(page, id))?.description).toBe('Better title')
  // Leaving the field saves too; an empty title gives the session its own name back.
  await heading.getByRole('button').click()
  await field.fill('')
  await page.locator('.statusbar').click()
  await expect(heading).toHaveText(first)
  await expect.poll(async () => (await listed(page, id))?.description ?? null).toBeNull()
  await page.reload()
  await expect(heading).toHaveText(first)
})

test('Copy ID copies the session id', async ({ page, context }) => {
  await context.grantPermissions(['clipboard-read', 'clipboard-write'])
  const id = await sessionWithReply(page, `Copy id ${Date.now()}`)
  await page.goto(`/sessions/${id}`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await page.locator('.page-head').getByRole('button', { name: 'Copy ID' }).click()
  await expect(page.locator('.page-head').getByRole('button', { name: 'Copied' })).toBeVisible()
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(id)
})

test('the status bar shows the context use against the window, the token total and the session age; a reply shows tokens in and out', async ({ page }) => {
  const id = await sessionWithReply(page, `Figures ${Date.now()}`)
  await page.goto(`/sessions/${id}`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const bar = page.locator('.statusbar')
  await expect(bar).toContainText(/Context \d+(\.\d)?k? \/ \d+(\.\d)?k \(\d+%\)/)
  await expect(bar).toContainText(/tokens used/)
  await expect(bar).toContainText(/Session \d\d:\d\d/)
  await expect(page.locator('section.transcript article').last().locator('.msg-meta')).toContainText(/\d+ tokens \(\d+ in, \d+ out\)/)
})

test('the status bar counts the tool calls that succeeded and failed, and keeps them across a reload', async ({ page }) => {
  const id = await sessionWithReply(page, `Tool tally ${Date.now()}`)
  await page.goto(`/sessions/${id}`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  // The stand-in's `tool:` turn runs HARNESS_LIST (works) and NO_SUCH_TOOL
  // (fails): one of each, so the counts are 1 and 1 under the Tools label.
  await box(page).fill('tool: look around')
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  await expect(page.locator('section.transcript article').last()).toContainText('Tools used', { timeout: 20_000 })
  const bar = page.locator('.statusbar')
  await expect(bar.locator('.tally-group')).toContainText('Tools')
  await expect(bar.locator('.ok.tally')).toHaveText('1')
  await expect(bar.locator('.bad.tally')).toHaveText('1')
  await expect(bar.locator('.ok.tally')).toHaveAttribute('aria-label', '1 tool call succeeded')
  await expect(bar.locator('.bad.tally')).toHaveAttribute('aria-label', '1 tool call failed')
  // The counts are the session's, not the loaded window's: a reload keeps them.
  await page.reload()
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await expect(page.locator('.statusbar .tally-group')).toContainText('Tools')
  await expect(page.locator('.statusbar .ok.tally')).toHaveText('1')
  await expect(page.locator('.statusbar .bad.tally')).toHaveText('1')
})

test('the model is changed for the next turns from the message box, and Seal notes it', async ({ page }) => {
  const id = await sessionWithReply(page, `Model change ${Date.now()}`, 'other-model')
  await page.goto(`/sessions/${id}`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const picker = page.locator('.composer').getByRole('combobox', { name: 'Model' })
  await expect(picker).toHaveValue('other-model')
  await picker.selectOption(FAKE_MODEL)
  await expect(page.getByRole('region', { name: /^Output of \/model use/ })).toContainText(`session model set to ollama/${FAKE_MODEL}`)
  await expect.poll(async () => (await listed(page, id))?.model).toBe(FAKE_MODEL)
  await expect(picker).toHaveValue(FAKE_MODEL)
})

test('a fork can start on another model', async ({ page }) => {
  const id = await sessionWithReply(page, `Fork model ${Date.now()}`, 'other-model')
  await page.goto(`/sessions/${id}`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await page.getByRole('region', { name: 'Messages' }).getByRole('article').nth(1).getByRole('link', { name: 'Branch session from here' }).click()
  await expect(page).toHaveURL(new RegExp(`/sessions/${id}/fork/\\d+$`))
  const picker = page.locator('.composer').getByRole('combobox', { name: 'Model' })
  await expect(picker).toHaveValue('other-model')
  await picker.selectOption(FAKE_MODEL)
  await page.getByRole('textbox', { name: 'First message to the fork' }).fill('Go on with the other model')
  await page.getByRole('button', { name: 'Start fork' }).click()
  await expect(page).toHaveURL(/\/sessions\/[^/]+$/)
  const fork = new URL(page.url()).pathname.split('/').pop()!
  expect(fork).not.toBe(id)
  await expect.poll(async () => (await listed(page, fork))?.model).toBe(FAKE_MODEL)
  expect((await listed(page, id))?.model).toBe('other-model')
})

test('a message sent while a turn runs waits for it, then gets its own reply', async ({ page }) => {
  test.setTimeout(120_000)
  const id = await sessionWithReply(page, `Queue ${Date.now()}`)
  await page.goto(`/sessions/${id}`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const send = page.getByRole('button', { name: 'Send', exact: true })
  await box(page).fill('slow: write a long report')
  await send.click()
  await expect(page.locator('.page-head .pill')).toHaveText('Working')
  await box(page).fill('and also this')
  await expect(send).toBeEnabled()
  await send.click()
  await expect(box(page)).toHaveValue('')
  await expect(page.locator('.composer')).toContainText('Sent. It starts when the running turn ends.')
  const last = page.locator('section.transcript article').last()
  await expect(last).toContainText(/Received: (\[web\] )?and also this/, { timeout: 90_000 })
  await expect(page.locator('.composer')).not.toContainText('Sent. It starts')
})

test('while a tool runs, the working line names it', async ({ page }) => {
  const id = await sessionWithReply(page, `Tool line ${Date.now()}`)
  await page.goto(`/sessions/${id}`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  // The stand-in's tools take a moment only, so every text the working line shows is recorded.
  await page.evaluate(() => {
    const seen: string[] = []
    ;(window as unknown as { seenWorking: string[] }).seenWorking = seen
    new MutationObserver(() => {
      for (const el of document.querySelectorAll('.result.is-working')) seen.push(el.textContent ?? '')
    }).observe(document.body, { subtree: true, childList: true, characterData: true })
  })
  await box(page).fill('tool: look around')
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  await expect(page.locator('section.transcript article').last()).toContainText('Tools used', { timeout: 20_000 })
  const seen = await page.evaluate(() => (window as unknown as { seenWorking: string[] }).seenWorking)
  expect(seen.some((t) => /is running (HARNESS_LIST|NO_SUCH_TOOL: nothing)/.test(t))).toBe(true)
})

test('an open question can be cancelled with its button or with Esc', async ({ page }) => {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'ask: Ship it? | Yes | No' } })).ok()).toBe(true)
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/questions`)).json()).length).toBe(1)
  await page.goto(`/sessions/${id}`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const card = page.getByRole('region', { name: 'Question' })
  await expect(card).toContainText('Ship it?')
  await card.getByRole('button', { name: 'Cancel the question' }).click()
  await expect(card).toHaveCount(0)
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/questions`)).json()).length).toBe(0)

  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/state`)).json()).turn, { timeout: 30_000 }).toBeNull()
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'ask: Again? | Yes | No', mode: 'queue' } })).ok()).toBe(true)
  await expect(card).toContainText('Again?')
  await card.getByRole('textbox').focus()
  await page.keyboard.press('Escape')
  await expect(card).toHaveCount(0)
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/questions`)).json()).length).toBe(0)
})
