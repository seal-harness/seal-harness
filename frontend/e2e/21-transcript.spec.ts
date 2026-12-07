import type { Page } from '@playwright/test'
import { chooseDetail, test, expect } from './fixtures'
import { openSession } from './sameFacts'

type Entry = { id: string; direction: string; payload: { content?: { type: string; id?: string; name?: string }[] } }

const entriesOf = async (page: Page, id: string) =>
  (await (await page.request.get(`/api/sessions/${id}/transcript`)).json()) as Entry[]

/** Sends a message through the API and waits for the turn's reply to be written. */
async function turn(page: Page, id: string, message: string): Promise<void> {
  const before = (await entriesOf(page, id)).filter((e) => e.direction === 'response').length
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message } })).ok()).toBe(true)
  await expect.poll(async () => {
    const entries = await entriesOf(page, id)
    const replies = entries.filter((e) => e.direction === 'response')
    // A reply with tool uses is followed by another once their results are in.
    return replies.length > before && !(replies[replies.length - 1]!.payload.content ?? []).some((b) => b.type === 'tool_use')
  }, { timeout: 15_000 }).toBe(true)
}

async function session(page: Page, ...messages: string[]): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  for (const m of messages) await turn(page, id, m)
  return id
}

const transcript = (page: Page) => page.getByRole('region', { name: 'Messages' })

test('what the agent shows the person is a message; thinking, the system prompt and the tools can be opened', async ({ page }) => {
  const id = await session(page, 'think: the plan', 'show: **Look** at the plan')
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const t = transcript(page)

  // The person's own message says "show:"; the agent's shows the text alone, as Markdown.
  const shown = t.getByRole('article').filter({ hasText: 'Look at the plan' }).filter({ hasNotText: 'show:' })
  await expect(shown).toHaveCount(1)
  await expect(shown.locator('strong')).toHaveText('Look')

  // Closed, the box previews the first line of the thought; opened, it shows all of it.
  // Position 3 already opens this, so the toggle is exercised the other way: close it, assert
  // it is really gone, then reopen. Without the closed-state assertion this would pass with a
  // dead control.
  const thought = t.getByRole('button', { name: /^Thinking\s+Thinking about the plan/ })
  await expect(thought).toHaveAttribute('aria-expanded', 'true')
  await thought.click()
  await expect(thought).toHaveAttribute('aria-expanded', 'false')
  // Scoped to this block's own region, not the whole transcript: the same words also appear
  // in the system prompt's body, so a page-wide "not" would never be true.
  await expect(t.locator('p').filter({ hasText: 'Thinking about the plan' })).toHaveCount(0)
  await thought.click()
  await expect(t.locator('p').filter({ hasText: 'Thinking about the plan' })).toHaveCount(1)

  const system = t.getByRole('group', { name: 'System prompt' })
  await expect(system).toBeVisible()
  const sysToggle = system.getByRole('button', { name: /System prompt/ })
  await expect(sysToggle).toHaveAttribute('aria-expanded', 'true')
  await sysToggle.click()
  await expect(sysToggle).toHaveAttribute('aria-expanded', 'false')
  await expect(system.locator('pre')).toHaveCount(0)
  await sysToggle.click()
  await expect(system.locator('pre')).not.toBeEmpty()
  const tools = t.getByRole('group', { name: 'Tools' })
  await expect(tools.getByRole('button', { name: /Tools \d+ tools: / })).toContainText('SHOW_HUMAN')
})

test("a step's whole input shows; a message's entry shows as recorded, as a tree or as text, and Escape closes it", async ({ page }) => {
  const id = await session(page, 'tool: look around')
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const t = transcript(page)
  // Position 3 already opens the steps row and each step's input, so both toggles are exercised
  // the other way — close, assert it is gone, reopen — which still proves they work.
  const stepsToggle = t.getByRole('button', { name: /2 steps/ })
  await expect(stepsToggle).toHaveAttribute('aria-expanded', 'true')
  await stepsToggle.click()
  await expect(stepsToggle).toHaveAttribute('aria-expanded', 'false')
  await expect(t.getByRole('listitem')).toHaveCount(0)
  await stepsToggle.click()
  await expect(t.getByRole('listitem').first()).toBeVisible()
  const inputToggle = t.getByRole('listitem').filter({ hasText: 'NO_SUCH_TOOL' }).getByRole('button', { name: /Hide input|Show input/ })
  if ((await inputToggle.textContent())?.includes('Hide')) {
    await inputToggle.click()
    await expect(t.getByLabel('Input of NO_SUCH_TOOL')).toHaveCount(0)
  }
  await t.getByRole('listitem').filter({ hasText: 'NO_SUCH_TOOL' }).getByRole('button', { name: 'Show input' }).click()
  await expect(t.getByLabel('Input of NO_SUCH_TOOL')).toContainText('"path": "nothing"')

  await t.getByRole('article').first().getByRole('button', { name: 'Show the recorded JSON of this message' }).click()
  const dialog = page.getByRole('dialog', { name: 'Message from You' })
  const tree = dialog.getByLabel('Formatted JSON')
  await expect(tree).toContainText('"messages": [')
  // Deeper levels start closed, saying what they hold.
  await tree.getByRole('button', { name: '{2 keys}' }).first().click()
  await tree.getByRole('button', { name: /content.*1 item/ }).click()
  await tree.getByRole('button', { name: '{2 keys}' }).first().click()
  await expect(tree).toContainText('"text": "tool: look around"')
  await dialog.getByRole('tab', { name: 'Raw' }).click()
  await expect(dialog.getByRole('tabpanel')).toContainText('"toolChoice": "ToolAuto"')
  await page.keyboard.press('Escape')
  await expect(dialog).toBeHidden()
})

test('a link to a message or a step opens the session there, marked; Copy link puts it in the address', async ({ page }) => {
  const id = await session(page, 'tool: first', ...Array.from({ length: 6 }, (_, i) => `filler ${i}`))
  await page.setViewportSize({ width: 1200, height: 600 })
  // openSession, not a bare goto: it waits for the transcript to finish
  // loading (section.transcript no longer aria-busy). A raw goto renders the
  // page before the fetch resolves, so the message this test clicks was not
  // there yet — under CI load that fetch took 18s and the click timed out.
  await openSession(page, id)
  const t = transcript(page)
  const reply = t.getByRole('article').filter({ hasText: /Received:.*filler 5/ })
  await reply.getByRole('button', { name: 'Copy link to this message' }).click()
  await expect(reply.getByRole('status')).toHaveText(/Link copied|Couldn't copy/)
  expect(new URL(page.url()).hash).not.toBe('')
  await expect(reply).toHaveClass(/is-target/)

  const call = (await entriesOf(page, id)).flatMap((e) => e.payload.content ?? []).find((b) => b.name === 'NO_SUCH_TOOL')
  await page.goto(`/sessions/${id}?ui=new#tc-${call!.id}`)
  const step = t.getByRole('listitem').filter({ hasText: 'NO_SUCH_TOOL' })
  await expect(step).toHaveClass(/is-target/)
  await expect(step).toBeInViewport()
  await expect(t.getByLabel('Input of NO_SUCH_TOOL')).toBeVisible()
})

test('Go to start takes the reader to the first message of a long session, loading what was not loaded', async ({ page }) => {
  test.setTimeout(120_000)
  const id = await session(page, ...Array.from({ length: 27 }, (_, i) => `message ${i + 1}`))
  await page.setViewportSize({ width: 1200, height: 600 })
  await page.goto(`/sessions/${id}?ui=new`)
  const t = transcript(page)
  // Wait for the rows before choosing a position: the control is in the page head as soon as
  // that renders, but folding before the transcript has loaded folds nothing.
  await expect(t.getByRole('article').last()).toContainText('message 27')
  await chooseDetail(page, 3)
  await page.getByRole('button', { name: 'Go to start' }).click()
  await expect(t.getByText('message 1', { exact: true })).toBeInViewport()
  await expect(page.getByText('Start of session')).toBeVisible()
})
