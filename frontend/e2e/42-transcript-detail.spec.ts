import type { Page } from '@playwright/test'
import { chooseDetail, detailPosition, expect, test } from './fixtures'

type Entry = { id: string; direction: string; payload: { content?: { type: string }[] } }

const entriesOf = async (page: Page, id: string) =>
  (await (await page.request.get(`/api/sessions/${id}/transcript`)).json()) as Entry[]

/** Sends a message through the API and waits for the turn to go quiet. */
async function turn(page: Page, id: string, message: string): Promise<void> {
  const before = (await entriesOf(page, id)).filter((e) => e.direction === 'response').length
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message } })).ok()).toBe(true)
  await expect.poll(async () => {
    const replies = (await entriesOf(page, id)).filter((e) => e.direction === 'response')
    return replies.length > before && !(replies[replies.length - 1]!.payload.content ?? []).some((b) => b.type === 'tool_use')
  }, { timeout: 15_000 }).toBe(true)
}

/** A session with one finished turn. */
async function session(page: Page, message: string): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  await turn(page, id, message)
  return id
}

/**
 * How much detail the transcript shows. The app opens at position 1, where a turn
 * reads as a conversation; the positions only ever add detail, and a chosen position
 * is remembered.
 */

const transcript = (page: Page) => page.getByRole('region', { name: 'Messages' })

test('a session opens at the first position, and a turn reads as a conversation there', async ({ page }) => {
  // A turn that ran several tools, so there is work to fold.
  const id = await session(page, 'tool: read the failing test')
  await page.goto(`/sessions/${id}?ui=new`)
  const t = transcript(page)
  await expect(t).toContainText('read the failing test', { timeout: 15_000 })

  // Position 1 is what a session opens at, before anyone chooses.
  expect(await detailPosition(page)).toBe(1)

  // Your message, one line standing in for the work, and the turn's reply.
  const work = t.getByRole('button', { name: 'Turn work' })
  await expect(work).toBeVisible()
  // The line says what happened — how long, how many, and what ran — not "Done."
  await expect(work).toContainText(/worked|did no work/)
  // Folded: the turn's tool steps are not on the page at this position.
  await expect(t.getByRole('button', { name: /\d+ steps?/ })).toHaveCount(0)

  // Opening the turn's own control reveals the work WITHOUT changing the position.
  await work.click()
  await expect(work).toHaveAttribute('aria-expanded', 'true')
  expect(await detailPosition(page)).toBe(1)
  await expect(t.getByRole('button', { name: /\d+ steps?/ }).first()).toBeVisible()
})

test('position 2 adds every reply and one line per step; position 3 adds inputs and results', async ({ page }) => {
  const id = await session(page, 'tool: look around')
  await page.goto(`/sessions/${id}?ui=new`)
  const t = transcript(page)
  await expect(t).toContainText('look around', { timeout: 15_000 })

  // 1: no steps row at all.
  await expect(t.getByRole('button', { name: /\d+ steps?/ })).toHaveCount(0)

  await chooseDetail(page, 2)
  // 2: the steps row, open, one line per step.
  const steps = t.getByRole('button', { name: /\d+ steps?/ }).first()
  await expect(steps).toBeVisible()
  await expect(steps).toHaveAttribute('aria-expanded', 'true')
  await expect(t.getByRole('listitem').first()).toBeVisible()

  await chooseDetail(page, 3)
  // 3: each step's input and result are shown, so the step list is there with its detail.
  await expect(t.getByRole('listitem').first()).toBeVisible()
  await expect(t.getByRole('button', { name: /Show input|Hide input/ }).first()).toBeVisible()
})

test('a position chosen by the reader is remembered after a reload', async ({ page }) => {
  const id = await session(page, 'Cache the provider model list')
  await page.goto(`/sessions/${id}?ui=new`)
  await expect(transcript(page)).toContainText('Cache the provider model list', { timeout: 15_000 })
  expect(await detailPosition(page)).toBe(1)

  // Choosing a position reaches the store every tab shares, so it survives a reload.
  await chooseDetail(page, 3)
  await page.reload()
  await expect(transcript(page)).toContainText('Cache the provider model list', { timeout: 15_000 })
  expect(await detailPosition(page)).toBe(3)

  // And it applies to another session too: one level for the reader.
  const other = await session(page, 'another session entirely')
  await page.goto(`/sessions/${other}?ui=new`)
  await expect(transcript(page)).toContainText('another session entirely', { timeout: 15_000 })
  expect(await detailPosition(page)).toBe(3)
})

test('the questions, notes and failures stay visible at every position', async ({ page }) => {
  // The rows the level never folds: an event the reader is a party to, not detail.
  const id = await session(page, 'tool: ask me something')
  await page.goto(`/sessions/${id}?ui=new`)
  const t = transcript(page)
  await expect(t).toContainText('ask me something', { timeout: 15_000 })
  for (const position of [1, 3]) {
    await chooseDetail(page, position)
    // Seal's own rows are still on the page, whatever the position: here the question the
    // agent asked, which is an event the reader is a party to rather than detail.
    await expect(t).toContainText('ask me something')
    await expect(t.locator('article, [role="group"]').first()).toBeVisible()
  }
})
