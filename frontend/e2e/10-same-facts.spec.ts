import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'
import { FAKE_MODEL } from './fake-ollama'
import { expectAgree, expectListFollowsHead, expectSameFacts, openSession, type SessionFacts } from './sameFacts'

/**
 * The same session looks the same live, after a reload and in a second tab.
 * Each test brings a session into one state while a page watches, then
 * compares what that page shows with a reload of it and with a freshly
 * opened tab, and checks the facts a person must see in that state. The
 * only fact allowed to differ is the message box's draft, which is kept per
 * browser tab (see `sameFacts.ts`).
 */


const stamp = () => `${Date.now().toString(36)}${Math.floor(Math.random() * 1000)}`

async function turnEnded(page: Page, id: string): Promise<void> {
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/state`)).json()).turn, { timeout: 30_000 }).toBeNull()
}

/**
 * A session on the Ollama stand-in with one finished turn (so it has its
 * title), opened in `page`. The provider is named: an earlier spec changes the default.
 */
async function openedSession(page: Page, title: string): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: { provider: 'ollama', model: FAKE_MODEL } })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: title } })).ok()).toBe(true)
  await expect.poll(async () => {
    const entries = (await (await page.request.get(`/api/sessions/${id}/transcript`)).json()) as { direction: string }[]
    return entries.some((e) => e.direction === 'response')
  }, { timeout: 30_000 }).toBe(true)
  await turnEnded(page, id)
  await openSession(page, id)
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(title)
  return id
}

/** Types a message in the page's message box and sends it. */
async function send(page: Page, text: string): Promise<void> {
  await page.getByRole('textbox', { name: /Message to/ }).fill(text)
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  await expect(page.getByRole('textbox', { name: /Message to/ })).toHaveValue('')
}

const authors = (f: SessionFacts) => f.transcript.rows.map((r) => r.author)
const nothingWritten = (f: SessionFacts) => expect(f.transcript.rows.filter((r) => r.writing), 'no reply is still being written').toEqual([])

test('idle with a finished reply: the same live, after a reload and in a second tab', async ({ page }) => {
  const title = `Same facts idle ${stamp()}`
  const id = await openedSession(page, title)
  await send(page, 'Summarise the build log')
  await expect(page.locator('section.transcript article')).toHaveCount(4)
  await expect(page.locator('section.transcript [aria-busy="true"]')).toHaveCount(0)
  await expect(page.locator('.page-head .pill')).toHaveCount(0)
  await expectListFollowsHead(page, id)
  await turnEnded(page, id)
  await expectSameFacts(page, id, {
    expected: (f) => {
      expect(f.title).toBe(title)
      expect(f.pill).toBeNull()
      expect(f.list).toEqual({ group: 'Active', icon: 'No activity' })
      expect(f.transcript.rows).toHaveLength(4)
      expect(authors(f)[2]).toBe('You')
      expect(f.transcript.rows[3]!.text).toMatch(/^Received: (\[web\] )?Summarise the build log/)
      nothingWritten(f)
      expect(f.headButtons).toEqual(['Files', 'Copy ID', ''])
      expect(f.box.enabled).toBe(true)
      expect(f.box.note).toBe('Ctrl Enter sends')
    },
  })
})

test('working: the same live, after a reload and in a second tab', async ({ page }) => {
  const id = await openedSession(page, `Same facts working ${stamp()}`)
  await send(page, 'slow: write a long report')
  await expect(page.locator('.page-head .pill')).toHaveText('Working')
  await expectListFollowsHead(page, id)
  await expect(page.locator('section.transcript [aria-busy="true"]')).toHaveCount(1)
  try {
    await expectSameFacts(page, id, {
      expected: (f) => {
        expect(f.pill).toBe('Working')
        expect(f.list).toEqual({ group: 'Active', icon: 'Working' })
        expect(f.headButtons).toEqual(['Stop this turn', 'Files', 'Copy ID', ''])
        expect(f.statusBar).toMatch(/Working since \d\d:\d\d/)
        expect(f.workingLine).toMatch(/is working\. You can stop this turn at any time\./)
        expect(f.transcript.rows.at(-1)?.writing, 'the reply is shown while it is written').toBe(true)
        expect(f.box.note).toBe('Ctrl Enter sends')
      },
    })
  } finally {
    await page.request.post(`/api/sessions/${id}/stop`)
    await turnEnded(page, id)
  }
})

test('waiting for an answer: the same live, after a reload and in a second tab', async ({ page }) => {
  const id = await openedSession(page, `Same facts waiting ${stamp()}`)
  await send(page, 'ask: Deploy to staging now? | Yes | Not yet')
  await expect(page.getByRole('region', { name: 'Question' })).toContainText('Deploy to staging now?')
  await expect(page.locator('.page-head .pill')).toHaveText('Waiting for you')
  await expectListFollowsHead(page, id)
  await expectSameFacts(page, id, {
    expected: (f) => {
      expect(f.pill).toBe('Waiting for you')
      expect(f.list).toEqual({ group: 'Active', icon: 'Needs you' })
      expect(f.cards).toHaveLength(1)
      expect(f.cards[0]!.kind).toBe('Question')
      expect(f.cards[0]!.head).toContain('Deploy to staging now?')
      expect(f.cards[0]!.buttons).toEqual(expect.arrayContaining(['Yes', 'Not yet']))
      expect(f.box.note).toBe('Answer the question above first. This box does not answer it.')
      nothingWritten(f)
    },
  })
})

/** Records every text the page head's pill shows from now on, in order (none shows as `-`). */
async function recordPill(page: Page): Promise<() => Promise<string[]>> {
  await page.evaluate(() => {
    const seen: string[] = []
    ;(window as unknown as { pills: string[] }).pills = seen
    const look = () => {
      const now = document.querySelector('.page-head .pill')?.textContent?.trim() || '-'
      if (seen[seen.length - 1] !== now) seen.push(now)
    }
    look()
    new MutationObserver(look).observe(document.body, { subtree: true, childList: true, characterData: true })
  })
  return () => page.evaluate(() => [...(window as unknown as { pills: string[] }).pills])
}

test('stopping: a second tab shows Stopping while the live page does, and both end the same', async ({ page }) => {
  const id = await openedSession(page, `Same facts stopping ${stamp()}`)
  await send(page, 'slow: write a long report')
  const head = page.locator('.page-head')
  await expect(head.locator('.pill')).toHaveText('Working')
  await expect(page.locator('section.transcript [aria-busy="true"]')).toHaveCount(1)
  // Stopping lasts only until Seal has ended the turn, so the second tab is
  // open before Stop, and both pages record every pill they show.
  const second = await page.context().newPage()
  try {
    await openSession(second, id)
    await expectListFollowsHead(page, id)
    await expectAgree(page, second, id, { label: 'A second tab' })
    const livePills = await recordPill(page)
    const secondPills = await recordPill(second)
    await head.getByRole('button', { name: 'Stop this turn' }).click()
    await expect(head.locator('.pill')).toHaveCount(0, { timeout: 15_000 })
    await turnEnded(page, id)
    await expectAgree(page, second, id, { label: 'A second tab' })
    expect(await livePills()).toEqual(['Working', 'Stopping', '-'])
    expect(await secondPills(), 'the second tab went through the same states').toEqual(['Working', 'Stopping', '-'])
  } finally {
    await second.close()
    await turnEnded(page, id)
  }
})

test('stopped: the same live, after a reload and in a second tab', async ({ page }) => {
  const id = await openedSession(page, `Same facts stopped ${stamp()}`)
  await send(page, 'slow: write a long report')
  const head = page.locator('.page-head')
  await expect(head.locator('.pill')).toHaveText('Working')
  await expect(page.locator('section.transcript [aria-busy="true"]')).toHaveCount(1)
  await head.getByRole('button', { name: 'Stop this turn' }).click()
  await expect(head.locator('.pill')).toHaveCount(0, { timeout: 15_000 })
  await expectListFollowsHead(page, id)
  await turnEnded(page, id)
  await expectSameFacts(page, id, {
    expected: (f) => {
      expect(f.pill).toBeNull()
      expect(f.list).toEqual({ group: 'Active', icon: 'No activity' })
      expect(f.headButtons).toEqual(['Files', 'Copy ID', ''])
      expect(f.statusBar ?? '').not.toContain('Working since')
      expect(f.workingLine).toBeNull()
      nothingWritten(f)
      // The stopped turn: the message, then one reply that keeps what was
      // written and says under it that it was stopped.
      const after = f.transcript.rows.slice(2)
      expect(after[0]?.text).toBe('slow: write a long report')
      expect(after.length, 'one row for the stopped reply').toBe(2)
      expect(after[1]?.text).toMatch(/^Received: .+ Stopped at \S+ The reply is incomplete\. Work already done isn't undone\.$/)
      expect(f.box.note).toBe('Ctrl Enter sends')
    },
  })
})

test('failed: the same live, after a reload and in a second tab', async ({ page }) => {
  const id = await openedSession(page, `Same facts failed ${stamp()}`)
  await send(page, 'fail: tidy the changelog')
  await expect(page.locator('.page-head .pill')).toHaveText('Failed', { timeout: 30_000 })
  await expectListFollowsHead(page, id)
  await turnEnded(page, id)
  await expectSameFacts(page, id, {
    expected: (f) => {
      expect(f.pill).toBe('Failed')
      expect(f.list).toEqual({ group: 'Active', icon: 'Failed' })
      expect(f.transcript.state).toBe('rows')
      const after = f.transcript.rows.slice(2)
      expect(after[0]?.text).toBe('fail: tidy the changelog')
      expect(after.length, 'the message, then one row saying the turn failed').toBe(2)
      expect(after[1]?.text).toMatch(/Turn failed/)
      nothingWritten(f)
      expect(f.box.enabled).toBe(true)
    },
  })
})

test('parked: the same live, after a reload and in a second tab', async ({ page }) => {
  const id = await openedSession(page, `Same facts parked ${stamp()}`)
  // Park it. Requirement 7: a parked session is NOT read-only — the message box
  // accepts text and there is no Restore control — so everything a person can do
  // with an Active session still works here.
  await page.locator('.page-head').getByRole('button', { name: /^Change status for/ }).click()
  await page.getByRole('menuitem', { name: 'Backlog' }).click()
  // Wait for the rail to have taken the change: the row leaves Active and the
  // Backlog fold appears. NOT expectListFollowsHead — a parked row is in a
  // collapsed fold, so it belongs to no open group and "list shows null" is the
  // correct agreement there, which is a different helper's job.
  await expect(page.getByRole('navigation', { name: 'Sessions' }).getByRole('button', { name: /Backlog \(1\)/ })).toBeVisible()
  await expectSameFacts(page, id, {
    expected: (f) => {
      // No status pill: status is a section, never a pill.
      expect(f.pill).toBeNull()
      // It is in the Backlog fold, which is collapsed, so no row is rendered.
      expect(f.list).toEqual({ group: null, icon: null })
      expect(f.notices).not.toContain('This session is archived.')
      expect(f.headButtons).toEqual(['Files', 'Copy ID', ''])
      expect(f.transcript.rows).toHaveLength(2)
      expect(f.box.enabled).toBe(true)
    },
  })
})


test('a reply a second tab asked for: the same in the first tab, after a reload and in another tab', async ({ page }) => {
  const id = await openedSession(page, `Same facts other tab ${stamp()}`)
  const other = await page.context().newPage()
  try {
    await openSession(other, id)
    await send(other, 'List the open pull requests')
    await expect(other.locator('section.transcript article')).toHaveCount(4)
    await expect(other.locator('section.transcript [aria-busy="true"]')).toHaveCount(0)
    await expect(page.locator('.page-head .pill')).toHaveCount(0)
    await expectListFollowsHead(page, id)
    await expectListFollowsHead(other, id)
    await turnEnded(page, id)
    // The first tab followed what the second one did.
    await expectAgree(other, page, id, { label: 'The first tab' })
    await expectSameFacts(page, id, {
      expected: (f) => {
        expect(f.pill).toBeNull()
        expect(f.list).toEqual({ group: 'Active', icon: 'No activity' })
        expect(f.transcript.rows).toHaveLength(4)
        expect(f.transcript.rows[2]).toMatchObject({ author: 'You', text: 'List the open pull requests' })
        expect(f.transcript.rows[3]!.text).toMatch(/^Received: (\[web\] )?List the open pull requests/)
        nothingWritten(f)
      },
    })
  } finally {
    await other.close()
  }
})


/** A session whose question was answered with "Yes" on the card, and whose turn then ended. */
async function answered(page: Page): Promise<string> {
  const id = await openedSession(page, `Same facts answered ${stamp()}`)
  await send(page, 'ask: Deploy to staging now? | Yes | Not yet')
  const card = page.getByRole('region', { name: 'Question' })
  await card.getByRole('button', { name: 'Yes' }).click()
  await expect(card).toHaveCount(0)
  await expect(page.locator('section.transcript article').last()).toContainText('Answer received:')
  await expect(page.locator('.page-head .pill')).toHaveCount(0)
  await expectListFollowsHead(page, id)
  await turnEnded(page, id)
  return id
}

test('after an answer: the same live, after a reload and in a second tab', async ({ page }) => {
  const id = await answered(page)
  await expectSameFacts(page, id, {
    expected: (f) => {
      expect(f.pill).toBeNull()
      expect(f.list).toEqual({ group: 'Active', icon: 'No activity' })
      expect(f.cards).toEqual([])
      expect(f.transcript.rows.at(-1)?.text).toMatch(/Answer received: .*Yes/)
      nothingWritten(f)
    },
  })
})

test('after an answer: every view records what was asked and what was chosen', async ({ page }) => {
  const id = await answered(page)
  await expectSameFacts(page, id, {
    expected: (f) => {
      // Not the message that asked for the question, nor the reply quoting the answer.
      const between = f.transcript.rows.slice(3, -1).map((r) => `${r.author}: ${r.text}`)
      expect(between.join('\n'), 'a row records the question').toContain('Deploy to staging now?')
      expect(between.join('\n'), 'a row records the choice').toMatch(/\bYes\b/)
    },
  })
})
