import type { Page } from '@playwright/test'
import { chooseDetail, chooseModel, test, expect } from './fixtures'
import { mkdir, symlink, writeFile } from 'node:fs/promises'
import { join } from 'node:path'

/** What the top bar's status says once live updates arrive: Connected, or the server's health. */
const connected = /^(Connected|All systems ready|Health unknown.*|Vault is locked|\d+ things? needs? attention)$/

/** Waits until two reads in a row agree, e.g. a scroll position after the wheel. */
async function steady(read: () => Promise<number>): Promise<void> {
  let last: number | undefined
  await expect.poll(async () => { const now = await read(); const same = now === last; last = now; return same }).toBe(true)
}

/** A session with one finished turn, made through the API. */
async function sessionWithTurn(page: Page, message: string): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  const sent = await page.request.post(`/api/sessions/${id}/send`, { data: { message } })
  expect(sent.ok()).toBe(true)
  return id
}

/** Waits until the session's turn has written its reply. */
async function replied(page: Page, id: string): Promise<void> {
  await expect.poll(async () => {
    const entries = await (await page.request.get(`/api/sessions/${id}/transcript`)).json()
    return (entries as { direction: string }[]).some((e) => e.direction === 'response')
  }).toBe(true)
}

test('a session opens by its address and shows its title', async ({ page }) => {
  const id = await sessionWithTurn(page, 'Cache the provider model list')
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await expect(page.getByRole('heading', { level: 1 })).toHaveText('Cache the provider model list')
})

test('the session list shows sessions and opens the one clicked', async ({ page }) => {
  const first = await sessionWithTurn(page, 'Write the release notes')
  await sessionWithTurn(page, 'Fix the flaky cron test')
  await page.goto(`/sessions/${first}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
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
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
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
  await replied(page, id)
  const sends: string[] = []
  page.on('request', (r) => { if (r.url().endsWith('/send')) sends.push(r.postData() ?? '') })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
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

test('a session shows its messages: who wrote them, when, and the formatted reply', async ({ page }) => {
  const id = await sessionWithTurn(page, 'List the open pull requests')
  await replied(page, id)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const messages = page.getByRole('region', { name: 'Messages' }).getByRole('article')
  await expect(messages).toHaveCount(2)
  const mine = messages.nth(0)
  await expect(mine.locator('.msg-meta')).toContainText('You')
  await expect(mine.locator('.msg-meta time')).toHaveText(/^\d\d:\d\d$/)
  await expect(mine).toContainText('List the open pull requests')
  const reply = messages.nth(1)
  await expect(reply.locator('strong', { hasText: 'Received:' })).toBeVisible()
  await expect(reply.getByRole('listitem')).toHaveCount(2)
  await expect(reply.locator('code', { hasText: 'make check' })).toBeVisible()
})

test('a session without messages says so', async ({ page }) => {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  await page.goto(`/sessions/${created.session_id as string}?ui=new`)
  await expect(page.getByRole('region', { name: 'Messages' })).toContainText('No messages yet.')
})

test('loading shows progress, a failed load offers Try again, and trying again shows the messages', async ({ page }) => {
  const id = await sessionWithTurn(page, 'Check the backup job')
  await replied(page, id)
  let release!: () => void
  const held = new Promise<void>((r) => (release = r))
  let attempt = 0
  await page.route(`**/api/sessions/${id}/transcript*`, async (route) => {
    attempt += 1
    if (attempt === 1) {
      await held
      await route.fulfill({ status: 200, contentType: 'text/html', body: '<html>proxy error</html>' })
    } else {
      await route.continue()
    }
  })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const messages = page.getByRole('region', { name: 'Messages' })
  await expect(messages.getByRole('status')).toHaveText('Loading messages…')
  release()
  const failure = messages.getByRole('alert')
  await expect(failure).toContainText('Could not load messages')
  await expect(messages.getByRole('article')).toHaveCount(0)
  await failure.getByRole('button', { name: 'Try again' }).click()
  await expect(messages.getByRole('article')).toHaveCount(2)
  await expect(messages).toContainText('Check the backup job')
})

test('a new message and its reply appear without reloading, and the reply grows in place while written', async ({ page }) => {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  let loads = 0
  page.on('request', (r) => { if (r.url().includes(`/api/sessions/${id}/transcript`)) loads += 1 })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const region = page.getByRole('region', { name: 'Messages' })
  await expect(region).toContainText('No messages yet.')

  // Watch the reply while it is written: its lengths, and whether its row is ever replaced.
  await page.evaluate(() => {
    const seen = { lengths: [] as number[], replaced: false, first: null as Element | null }
    ;(window as unknown as { seen: typeof seen }).seen = seen
    new MutationObserver(() => {
      const busy = document.querySelector('.msg [aria-busy="true"]')
      if (!busy) return
      const row = busy.closest('.msg')
      if (seen.first === null) seen.first = row
      else if (seen.first !== row) seen.replaced = true
      seen.lengths.push(busy.textContent?.length ?? 0)
    }).observe(document.body, { subtree: true, childList: true, characterData: true })
  })

  const sent = await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'Rotate the signing key' } })
  expect(sent.ok()).toBe(true)
  const messages = region.getByRole('article')
  await expect(messages).toHaveCount(2)
  await expect(messages.nth(0)).toContainText('Rotate the signing key')
  await expect(messages.nth(1)).toContainText('when you are done.')
  await expect(messages.nth(1).locator('[aria-busy="true"]')).toHaveCount(0)

  const seen = await page.evaluate(() => {
    const s = (window as unknown as { seen: { lengths: number[]; replaced: boolean } }).seen
    return { distinct: new Set(s.lengths).size, replaced: s.replaced }
  })
  expect(seen.distinct).toBeGreaterThan(1)
  expect(seen.replaced).toBe(false)
  expect(loads).toBe(1)
})
// The finished reply is drawn under the key it was written under, so its element stays.
// Found: when the reply finishes, its row is replaced by a new element (focus and selection in it are lost).
test('a reply keeps its row when it finishes', async ({ page }) => {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const region = page.getByRole('region', { name: 'Messages' })
  await expect(region).toContainText('No messages yet.')
  // The first row seen being written.
  await page.evaluate(() => {
    const seen = { first: null as Element | null }
    ;(window as unknown as { seen: typeof seen }).seen = seen
    new MutationObserver(() => {
      const row = document.querySelector('.msg [aria-busy="true"]')?.closest('.msg') ?? null
      if (seen.first === null && row !== null) seen.first = row
    }).observe(document.body, { subtree: true, childList: true, characterData: true })
  })
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'Rotate the signing key' } })).ok()).toBe(true)
  const messages = region.getByRole('article')
  await expect(messages.nth(1)).toContainText('when you are done.')
  await expect(messages.nth(1).locator('[aria-busy="true"]')).toHaveCount(0)
  const kept = await page.evaluate(() => {
    const first = (window as unknown as { seen: { first: Element | null } }).seen.first
    const rows = document.querySelectorAll('.msg')
    return { written: first !== null, same: first === rows[rows.length - 1], connected: first?.isConnected ?? false }
  })
  expect(kept).toEqual({ written: true, same: true, connected: true })
})

/** A session whose turn is waiting on a question, made through the API. */
async function sessionAsking(page: Page, ask: string): Promise<string> {
  const id = await sessionWithTurn(page, ask)
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/questions`)).json()).length).toBe(1)
  return id
}

test('an open question shows as a card with its choices', async ({ page }) => {
  const id = await sessionAsking(page, 'ask: Which colour should the badge be? | Blue | Green')
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const card = page.getByRole('region', { name: 'Question' })
  await expect(card).toContainText('Which colour should the badge be?')
  await expect(card.getByRole('button', { name: 'Blue' })).toBeVisible()
  await expect(card.getByRole('button', { name: 'Green' })).toBeVisible()
  // No choice looks chosen or recommended: both are drawn alike.
  expect(await card.getByRole('button', { name: 'Blue' }).getAttribute('class')).toBe(await card.getByRole('button', { name: 'Green' }).getAttribute('class'))
})

test('a question written as markdown is shown formatted, not as its asterisks', async ({ page }) => {
  const id = await sessionAsking(page, 'ask: **Heads up**: the build is red, so - read the log first. | Yes | No')
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const card = page.getByRole('region', { name: 'Question' })
  await expect(card.locator('p.msg-body strong.strong')).toHaveText('Heads up')
  await expect(card).toContainText('the build is red')
  await expect(card).not.toContainText('**Heads up**')
})

test('a question asked while the page is open appears without reloading', async ({ page }) => {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await expect(page.getByRole('region', { name: 'Messages' })).toContainText('No messages yet.')
  await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'ask: Ship it today? | Yes | No' } })
  await expect(page.getByRole('region', { name: 'Question' })).toContainText('Ship it today?')
})

test('a choice answers the question: the card closes and the turn continues with that answer', async ({ page }) => {
  const id = await sessionAsking(page, 'ask: Which colour should the badge be? | Blue | Green')
  const answers: string[] = []
  page.on('request', (r) => { if (r.url().endsWith('/answer')) answers.push(r.postData() ?? '') })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const card = page.getByRole('region', { name: 'Question' })
  await card.getByRole('button', { name: 'Green' }).click()
  await expect(card).toHaveCount(0)
  expect(answers.map((a) => JSON.parse(a))).toEqual([{ answer: 'Green' }])
  const reply = page.getByRole('region', { name: 'Messages' }).getByRole('article').filter({ hasText: 'Answer received:' })
  await expect(reply).toContainText('Green')
  await expect(reply).not.toContainText('Blue')
})

test('an answered question stays in the transcript with the answer chosen, live and after a reload', async ({ page }) => {
  const id = await sessionAsking(page, 'ask: Which colour should the badge be? | Blue | Green')
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const card = page.getByRole('region', { name: 'Question' })
  await card.getByRole('button', { name: 'Green' }).click()
  await expect(card).toHaveCount(0)
  const messages = page.getByRole('region', { name: 'Messages' })
  const decision = messages.getByRole('article', { name: 'Question: Answered' })
  // Open at the last position: the question itself is drawn, in full.
  await expect(decision.getByRole('button', { name: /Which colour should the badge be\?/ })).toHaveAttribute('aria-expanded', 'true')
  await expect(decision).toContainText('Which colour should the badge be?')
  await expect(decision).toContainText('Green')
  await expect(decision).not.toContainText('Blue')
  await expect(decision.locator('time')).toHaveCount(1)
  // After the question, before the reply that used the answer.
  const order = async () => messages.getByRole('article').evaluateAll((els) => els.map((e) => e.getAttribute('aria-label')))
  await expect(messages.getByRole('article').filter({ hasText: 'Answer received:' })).toBeVisible()
  const live = await order()
  expect(live.indexOf('Question: Answered')).toBe(live.length - 2)
  await page.reload()
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await expect(decision).toContainText('Which colour should the badge be?')
  await expect(decision).toContainText('Green')
  expect(await order()).toEqual(live)
})

test('an answered question is closed to one line of its words at the first positions, and the level opens it', async ({ page }) => {
  const id = await sessionAsking(page, 'ask: **Heads up**: the build is red, so read the log first. | Yes | No')
  await page.goto(`/sessions/${id}?ui=new`)
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  const card = page.getByRole('region', { name: 'Question' })
  await card.getByRole('button', { name: 'Yes' }).click()
  await expect(card).toHaveCount(0)
  const decision = page.getByRole('region', { name: 'Messages' }).getByRole('article', { name: 'Question: Answered' })
  const control = decision.getByRole('button', { name: /Heads up/ })
  // At the first position it is closed, and its one line is the question's words, never its markup.
  await chooseDetail(page, 1)
  await expect(control).toHaveAttribute('aria-expanded', 'false')
  await expect(control).toContainText('Heads up: the build is red, so read the log first.')
  await expect(control).not.toContainText('**')
  await expect(decision.locator('.msg-body')).toHaveCount(0)
  // The second position still folds it: only the last one opens it.
  await chooseDetail(page, 2)
  await expect(control).toHaveAttribute('aria-expanded', 'false')
  // The last position draws the question as markdown.
  await chooseDetail(page, 3)
  await expect(control).toHaveAttribute('aria-expanded', 'true')
  await expect(decision.locator('p.msg-body strong.strong')).toHaveText('Heads up')
  await expect(decision).not.toContainText('**Heads up**')
  // A person can close it again at the last position, and open it at the first.
  await control.click()
  await expect(control).toHaveAttribute('aria-expanded', 'false')
  await chooseDetail(page, 1)
  await control.click()
  await expect(control).toHaveAttribute('aria-expanded', 'true')
  await expect(decision.locator('p.msg-body strong.strong')).toHaveText('Heads up')
})

test('a question cancelled without an answer shows as not answered, live and after a reload', async ({ page }) => {
  const id = await sessionAsking(page, 'ask: Merge now? | Yes | No')
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const card = page.getByRole('region', { name: 'Question' })
  await expect(card).toContainText('Merge now?')
  // Closed elsewhere (another client, or a timeout): the turn goes on without an answer.
  const [q] = await (await page.request.get(`/api/sessions/${id}/questions`)).json()
  expect(await (await page.request.post(`/api/sessions/${id}/questions/${q.id}/cancel`)).json()).toMatchObject({ cancelled: true })
  await expect(card).toHaveCount(0)
  const messages = page.getByRole('region', { name: 'Messages' })
  const decision = messages.getByRole('article', { name: 'Question: Not answered' })
  await expect(decision).toContainText('Merge now?')
  await expect(decision).not.toContainText('no answer given')
  await expect(messages.getByRole('article', { name: 'Question: Answered' })).toHaveCount(0)
  await page.reload()
  await expect(decision).toContainText('Merge now?')
  await expect(messages.getByRole('article', { name: 'Question: Answered' })).toHaveCount(0)
})

test('tools used in a turn show as one closed steps row that opens to each step, the failed one marked', async ({ page }) => {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await expect(page.getByRole('region', { name: 'Messages' })).toContainText('No messages yet.')
  await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'tool: look around' } })
  const messages = page.getByRole('region', { name: 'Messages' })
  // Live, without a reload.
  const steps = messages.getByRole('article', { name: '2 steps, 1 failed' })
  await expect(steps).toBeVisible()
  await expect(messages.getByRole('article').filter({ hasText: 'Tools used.' })).toBeVisible()
  const check = async () => {
    const toggle = steps.getByRole('button', { name: /2 steps/ })
    // This runs twice (live, then after a reload). At position 3 the row starts OPEN, so it is
    // closed first if it is open: the claim is that the toggle works both ways, not that it
    // starts either way.
    if ((await toggle.getAttribute('aria-expanded')) === 'true') await toggle.click()
    await expect(toggle).toHaveAttribute('aria-expanded', 'false')
    await expect(steps.getByRole('list', { name: 'Steps' })).toHaveCount(0)
    await toggle.click()
    await expect(toggle).toHaveAttribute('aria-expanded', 'true')
    const items = steps.getByRole('list', { name: 'Steps' }).getByRole('listitem')
    await expect(items).toHaveCount(2)
    await expect(items.nth(0)).toContainText('HARNESS_LIST')
    await expect(items.nth(0).getByRole('img', { name: 'Done' })).toBeVisible()
    await expect(items.nth(1)).toContainText('NO_SUCH_TOOL')
    await expect(items.nth(1).getByRole('img', { name: 'Failed' })).toBeVisible()
    await toggle.click()
    await expect(steps.getByRole('list', { name: 'Steps' })).toHaveCount(0)
  }
  await check()
  // Between the message and the reply, also after a reload.
  const labels = () => messages.getByRole('article').evaluateAll((els) => els.map((e) => e.getAttribute('aria-label')))
  expect((await labels())[1]).toBe('2 steps, 1 failed')
  await page.reload()
  await expect(steps).toBeVisible()
  expect((await labels())[1]).toBe('2 steps, 1 failed')
  await check()
})

test('a question answered elsewhere first says it is no longer open', async ({ page }) => {
  const id = await sessionAsking(page, 'ask: Merge now? | Yes | No')
  // Pass the live stream through, but hold back the frame that would close the card,
  // so this page still offers the question after it was answered elsewhere.
  await page.routeWebSocket(/./, (ws) => {
    const server = ws.connectToServer()
    ws.onMessage((m) => server.send(m))
    server.onMessage((m) => { if (!String(m).includes('"ask_resolved"')) ws.send(m) })
  })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const card = page.getByRole('region', { name: 'Question' })
  await expect(card).toContainText('Merge now?')
  const [q] = await (await page.request.get(`/api/sessions/${id}/questions`)).json()
  const elsewhere = await page.request.post(`/api/sessions/${id}/questions/${q.id}/answer`, { data: { answer: 'No' } })
  expect(await elsewhere.json()).toMatchObject({ accepted: true })
  await card.getByRole('button', { name: 'Yes' }).click()
  await expect(card).toContainText('This question is no longer open.')
  await expect(card.getByRole('button')).toHaveCount(0)
})

test('an answer typed on the card answers the question and the turn continues with it', async ({ page }) => {
  const id = await sessionAsking(page, 'ask: Which environment should I deploy to?')
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const card = page.getByRole('region', { name: 'Question' })
  await card.getByRole('textbox', { name: 'Your answer' }).fill('staging-eu')
  await card.getByRole('button', { name: 'Send answer' }).click()
  await expect(card).toHaveCount(0)
  const reply = page.getByRole('region', { name: 'Messages' }).getByRole('article').filter({ hasText: 'Answer received:' })
  await expect(reply).toContainText('staging-eu')
})

test('while a question is open, the message box points to the question and sends nothing; the text stays, also after a reload', async ({ page }) => {
  const id = await sessionAsking(page, 'ask: Merge now? | Yes | No')
  const posts: string[] = []
  page.on('request', (r) => { if (r.method() === 'POST') posts.push(new URL(r.url()).pathname) })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await expect(page.getByRole('region', { name: 'Question' })).toContainText('Merge now?')
  const box = page.getByRole('textbox', { name: /Message to/ })
  const composer = page.locator('.composer')
  const send = page.getByRole('button', { name: 'Send', exact: true })
  await box.fill('Yes, and add a note')
  await expect(composer).toContainText('Answer the question above first. This box does not answer it.')
  await expect(send).toBeDisabled()
  await box.press('Control+Enter')
  await expect(box).toHaveValue('Yes, and add a note')
  // The question is still open: on the card with its choices, in the page head, and at the gateway.
  const card = page.getByRole('region', { name: 'Question' })
  await expect(card).toContainText('Merge now?')
  await expect(card.getByRole('button', { name: 'Yes' })).toBeEnabled()
  await expect(page.locator('.page-head .pill')).toHaveText('Waiting for you')
  expect(((await (await page.request.get(`/api/sessions/${id}/questions`)).json()) as { question: string }[]).map((q) => q.question)).toEqual(['Merge now?'])
  await page.reload()
  await expect(page.getByRole('region', { name: 'Question' })).toContainText('Merge now?')
  await expect(box).toHaveValue('Yes, and add a note')
  await expect(composer).toContainText('Answer the question above first.')
  await expect(send).toBeDisabled()
  expect(posts.filter((p) => p.endsWith('/send') || p.endsWith('/answer'))).toEqual([])
  expect(((await (await page.request.get(`/api/sessions/${id}/questions`)).json()) as { question: string }[]).map((q) => q.question)).toEqual(['Merge now?'])
  await expect(page.locator('.page-head .pill')).toHaveText('Waiting for you')
})

test('a working session shows Working with Stop; Stop shows Stopping until the turn ends', async ({ page }) => {
  const id = await sessionWithTurn(page, 'Warm up')
  await replied(page, id)
  // The gateway may end the turn within milliseconds of the Stop. So that
  // the page can be seen before it hears the end, what the gateway says
  // from the turn's end on is held back, in order, until let through.
  let holding = false
  const held: (string | Buffer)[] = []
  let toPage = (_m: string | Buffer) => {}
  await page.routeWebSocket(() => true, (ws) => {
    const server = ws.connectToServer()
    toPage = (m) => ws.send(m)
    server.onMessage((m) => {
      const ended = typeof m === 'string' && m.includes('"activity"') && m.includes(id) && m.includes('"state":"ended"')
      if (holding && ended) held.push(m)
      else if (held.length > 0) held.push(m)
      else ws.send(m)
    })
  })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const head = page.locator('.page-head')
  await expect(head.locator('.pill')).toHaveCount(0)
  await page.getByRole('textbox', { name: /Message to/ }).fill('slow: write a long report')
  await page.getByRole('button', { name: 'Send' }).click()
  await expect(head.locator('.pill')).toHaveText('Working')
  await expect(head.locator('h1 .clip')).toHaveAttribute('title', /Started in the web app/)
  holding = true
  await head.getByRole('button', { name: 'Stop this turn' }).click()
  await expect(head.locator('.pill')).toHaveText('Stopping')
  await expect(head.getByRole('button', { name: 'Stopping…' })).toBeDisabled()
  holding = false
  for (const m of held.splice(0)) toPage(m)
  await expect(head.locator('.pill')).toHaveCount(0, { timeout: 15_000 })
  await expect(head.getByRole('button', { name: /Stop/ })).toHaveCount(0)
})

// A turn waiting for an answer has not ended, so the gateway sends no new
// list for it; the question makes the page reload the list once, so the new
// session's title shows.
test('the session list follows the gateway: new sessions and questions appear without reloading', async ({ page }) => {
  const id = await sessionWithTurn(page, 'Already here')
  await replied(page, id)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  await expect(rail).toContainText('Already here')
  const title = `Ship build ${Date.now()} now?`
  const other = await sessionWithTurn(page, `ask: ${title} | Yes | No`)
  const row = rail.getByRole('link', { name: new RegExp(title.replace(/[?]/g, '\\?')) })
  await expect(row).toBeVisible()
  await expect(row.locator('[aria-label="Needs you"]')).toBeVisible()
  // What waits for you is on top of Active tabs, above the session open here.
  await expect(rail.locator('.rail-group').first()).toContainText('Active tabs')
  // The row is a wrapper div; the title lives in its a.srow-main anchor.
  await expect(rail.locator('a.srow-main').first()).toContainText(title)
  void other
})

test('the top bar says whether live updates arrive, and a lost connection is explained', async ({ page }) => {
  const id = await sessionWithTurn(page, 'Connection check')
  let refuse = false
  let current: { close(): Promise<void> } | null = null
  await page.routeWebSocket(() => true, (ws) => {
    if (refuse) { void ws.close(); return }
    current = ws
    ws.connectToServer()
  })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  // Once connected, the top bar shows the server's health in place of "Connected".
  const status = page.locator('.topbar .health')
  await expect(status).toHaveText(connected)
  refuse = true
  await current!.close()
  await expect(status).toHaveText('Reconnecting')
  await expect(page.getByText('Live updates are disconnected. Reconnecting…')).toBeVisible()
  refuse = false
  await page.getByRole('button', { name: 'Reconnect now' }).click()
  await expect(status).toHaveText(connected)
  await expect(page.getByText('Live updates are disconnected. Reconnecting…')).toHaveCount(0)
})

/** Sends each message through the API, waiting for its turn to end before the next. */
async function sendEach(page: Page, id: string, messages: string[]): Promise<void> {
  for (const message of messages) {
    const before = await responses(page, id)
    const sent = await page.request.post(`/api/sessions/${id}/send`, { data: { message } })
    expect(sent.ok()).toBe(true)
    await expect.poll(() => responses(page, id), { intervals: [50], timeout: 30_000 }).toBe(before + 1)
    await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/state`)).json()).turn, { intervals: [50] }).toBeNull()
  }
}

async function responses(page: Page, id: string): Promise<number> {
  const entries = (await (await page.request.get(`/api/sessions/${id}/transcript`)).json()) as { direction: string }[]
  return entries.filter((e) => e.direction === 'response').length
}

type ShownRow = { key: string; text: string }

/**
 * Every message the transcript shows, scrolling from the end to the start.
 * Only rows near the view are on the page, so each look is one window: no
 * window may hold a message twice, and each must overlap the rows already
 * seen, so the windows join into the whole list in order.
 */
async function shownRows(page: Page): Promise<ShownRow[]> {
  const scroller = page.locator('section.transcript')
  let all: ShownRow[] = []
  for (let look = 0; look < 200; look++) {
    const rows = await page.locator('section.transcript article').evaluateAll((els) =>
      els.map((el) => ({ key: el.getAttribute('data-scroll-key') ?? '', text: el.querySelector('.msg-body')?.textContent ?? '' })),
    )
    expect(new Set(rows.map((r) => r.key)).size, 'a message shown twice').toBe(rows.length)
    if (all.length === 0) all = rows
    else {
      const join = rows.findIndex((r) => r.key === all[0]!.key)
      expect(join, 'windows overlap').toBeGreaterThanOrEqual(0)
      expect(rows.slice(join).map((r) => r.key)).toEqual(all.slice(0, rows.length - join).map((r) => r.key))
      all = [...rows.slice(0, join), ...all]
    }
    const top = await scroller.evaluate((el) => el.scrollTop)
    if (top <= 0) break
    await scroller.evaluate((el) => { el.scrollTop = Math.max(0, el.scrollTop - el.clientHeight / 2) })
    await page.evaluate(() => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))))
  }
  return all
}

/** What a freshly opened page shows: each message and its reply, then the notices after it. */
function expectedRows(turns: number, stopsPerTurn: number): string[] {
  const out: string[] = []
  for (let k = 0; k <= turns; k++) {
    out.push(`Catch-up ${k}`, `reply to Catch-up ${k}`)
    if (k > 0) for (let i = 0; i < stopsPerTurn; i++) out.push('Stopped. Nothing was running.')
  }
  return out
}

function describeRow(r: ShownRow): string {
  const m = /^(Received:\s*(?:\[[^\]]*\]\s*)?)?Catch-up (\d+)/.exec(r.text.trim())
  if (m) return m[1] ? `reply to Catch-up ${m[2]}` : `Catch-up ${m[2]}`
  return r.text.trim()
}

test('after a long disconnection, every message that arrived meanwhile is shown once and in order', async ({ page }) => {
  test.setTimeout(120_000)
  const id = await sessionWithTurn(page, 'Catch-up 0')
  await replied(page, id)
  let refuse = false
  let current: { close(): Promise<void> } | null = null
  const replayEnds: string[] = []
  await page.routeWebSocket(() => true, (ws) => {
    if (refuse) { void ws.close(); return }
    current = ws
    const server = ws.connectToServer()
    ws.onMessage((m) => server.send(m))
    server.onMessage((m) => {
      if (String(m).includes('"replay-end"')) replayEnds.push(String(m))
      ws.send(m)
    })
  })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const status = page.locator('.topbar .health')
  await expect(status).toHaveText(connected)
  await expect(page.locator('section.transcript article')).toHaveCount(2)

  // More is written than the stream's catch-up replays (the newest 50
  // entries) while the page can't hear it. A /stop with nothing running
  // writes one note without a model call, so most entries are those.
  refuse = true
  await current!.close()
  await expect(status).toHaveText('Reconnecting')
  const turns = 4
  const stops = 14
  for (let k = 1; k <= turns; k++) {
    await sendEach(page, id, [`Catch-up ${k}`])
    for (let i = 0; i < stops; i++) {
      const sent = await page.request.post(`/api/sessions/${id}/send`, { data: { message: '/stop' } })
      expect(sent.ok()).toBe(true)
    }
  }
  const total = (await (await page.request.get(`/api/sessions/${id}/transcript`)).json()) as unknown[]
  expect(total.length).toBe(2 + turns * (2 + stops))

  refuse = false
  replayEnds.length = 0
  await page.getByRole('button', { name: 'Reconnect now' }).click()
  await expect(status).toHaveText(connected)
  // The catch-up replay couldn't reach back far enough, and said so.
  await expect.poll(() => replayEnds.some((f) => f.includes('"resync":true'))).toBe(true)
  await expect(page.locator('.topline')).toHaveCount(0)
  await expect(page.locator('section.transcript article').last()).toContainText('Stopped. Nothing was running.')
  const caughtUp = await shownRows(page)
  // The page shows exactly what a freshly opened page shows.
  const fresh = await page.context().newPage()
  await fresh.goto(`/sessions/${id}?ui=new`)
  await expect(fresh.locator('.topbar .health')).toHaveText(connected)
  await expect(fresh.locator('section.transcript article').last()).toBeVisible()
  expect(caughtUp).toEqual(await shownRows(fresh))
  expect(caughtUp.map(describeRow).filter((r) => r.startsWith('reply to'))).toEqual(
    Array.from({ length: turns + 1 }, (_, k) => `reply to Catch-up ${k}`),
  )
})

test('after the gateway restarts, the session is loaded again once and nothing is shown twice', async ({ page }) => {
  const id = await sessionWithTurn(page, 'Catch-up 0')
  await replied(page, id)
  let loads = 0
  page.on('request', (r) => { if (r.url().includes(`/api/sessions/${id}/transcript`)) loads += 1 })
  let refuse = false
  let connections = 0
  let current: { close(): Promise<void> } | null = null
  // The second connection reaches a "restarted" gateway: its hello carries a new restart id.
  await page.routeWebSocket(() => true, (ws) => {
    if (refuse) { void ws.close(); return }
    current = ws
    const restarted = ++connections > 1
    const server = ws.connectToServer()
    ws.onMessage((m) => server.send(m))
    server.onMessage((m) => {
      const text = String(m)
      ws.send(restarted && text.includes('"type":"hello"') ? text.replace(/"bootId":"[^"]*"/, '"bootId":"restarted"') : text)
    })
  })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const status = page.locator('.topbar .health')
  await expect(status).toHaveText(connected)
  await expect(page.locator('section.transcript article')).toHaveCount(2)
  expect(loads).toBe(1)

  refuse = true
  await current!.close()
  await expect(status).toHaveText('Reconnecting')
  await sendEach(page, id, ['Catch-up 1', 'Catch-up 2'])
  refuse = false
  await page.getByRole('button', { name: 'Reconnect now' }).click()
  await expect(status).toHaveText(connected)
  await expect(page.locator('section.transcript article')).toHaveCount(6)
  await expect.poll(() => loads).toBe(2)
  expect((await shownRows(page)).map(describeRow)).toEqual(expectedRows(2, 0))
  // No second reload follows once the page has caught up and settled.
  await expect(page.locator('.topbar')).not.toContainText('Catching up')
  expect(loads).toBe(2)
})

/** A session whose working copy holds a few files, written straight to disk. */
async function sessionWithFiles(page: Page, title: string): Promise<{ id: string; root: string }> {
  const id = await sessionWithTurn(page, title)
  const { path: root } = await (await page.request.get(`/api/sessions/${id}/workdir`)).json() as { path: string }
  await mkdir(join(root, 'src', 'Seal'), { recursive: true })
  await writeFile(join(root, 'README.md'), '# Read me <b>not bold</b>\nsecond line\n')
  await writeFile(join(root, 'src', 'Seal', 'Cache.hs'), 'module Seal.Cache where\n')
  await symlink('/etc', join(root, 'outside')).catch(() => {})
  return { id, root }
}

test('Files opens the working copy beside the transcript; folders, crumbs and a file shown as text; close gives focus back', async ({ page }) => {
  const { id, root } = await sessionWithFiles(page, 'Files panel session')
  const asked: string[] = []
  page.on('request', (r) => { if (r.url().includes('/api/files')) asked.push(new URL(r.url()).searchParams.get('path') ?? '') })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const files = page.getByRole('button', { name: 'Files', exact: true })
  await files.click()
  await expect(files).toHaveAttribute('aria-expanded', 'true')
  const panel = page.getByRole('complementary', { name: "Files in this session's working copy" })
  const table = panel.getByRole('table')
  await expect(table.getByRole('row')).toHaveCount(4)
  await expect(table.getByRole('row').nth(1)).toContainText('src')
  // A link could lead anywhere: it is listed but can't be opened.
  await expect(table.getByRole('row', { name: /outside/ })).toContainText('link')
  await expect(table.getByRole('row', { name: /outside/ }).getByRole('button')).toHaveCount(0)
  await table.getByRole('button', { name: /src/ }).click()
  await table.getByRole('button', { name: /Seal/ }).click()
  const crumbs = panel.getByRole('navigation', { name: 'Folder' })
  await expect(crumbs.locator('[aria-current=page]')).toHaveText('Seal')
  await table.getByRole('button', { name: /Cache\.hs/ }).click()
  await expect(panel.getByLabel('Text of Cache.hs')).toHaveText('module Seal.Cache where\n')
  await crumbs.getByRole('button', { name: root.split('/').pop()! }).click()
  await table.getByRole('button', { name: /README\.md/ }).click()
  const text = panel.getByLabel('Text of README.md')
  await expect(text).toContainText('# Read me <b>not bold</b>')
  await expect(panel.locator('b')).toHaveCount(0)
  // Every path asked for is inside the session's folder.
  expect(asked.length).toBeGreaterThan(0)
  for (const p of asked) expect(p === root || p.startsWith(`${root}/`)).toBe(true)
  await panel.getByRole('button', { name: 'Close files panel' }).click()
  await expect(panel).toHaveCount(0)
  await expect(files).toBeFocused()
  await expect(page.getByRole('region', { name: 'Messages' })).toContainText('Files panel session')
})

test('Download saves the shown file through a request, once', async ({ page }) => {
  const { id } = await sessionWithFiles(page, 'Files download session')
  const downloads: string[] = []
  page.on('request', (r) => { if (r.url().includes('/api/files/download')) downloads.push(r.url()) })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await page.getByRole('button', { name: 'Files', exact: true }).click()
  const panel = page.getByRole('complementary', { name: "Files in this session's working copy" })
  await panel.getByRole('button', { name: /README\.md/ }).click()
  const saved = page.waitForEvent('download')
  await panel.getByRole('button', { name: 'Download' }).click()
  const file = await saved
  expect(file.suggestedFilename()).toBe('README.md')
  await expect(panel.getByText('Downloaded.')).toBeVisible()
  expect(downloads).toHaveLength(1)
})

test('a session whose working copy does not exist yet says so', async ({ page }) => {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  await page.goto(`/sessions/${created.session_id as string}?ui=new`)
  await page.getByRole('button', { name: 'Files', exact: true }).click()
  const panel = page.getByRole('complementary', { name: "Files in this session's working copy" })
  await expect(panel).toContainText(/isn't there|empty/)
})

test('New session opens the start page; Start makes one session, sends the message and opens it', async ({ page }) => {
  const id = await sessionWithTurn(page, 'Some earlier session')
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const creates: string[] = []
  page.on('request', (r) => { if (r.method() === 'POST' && r.url().endsWith('/api/sessions/new')) creates.push(r.postData() ?? '') })
  await page.getByRole('navigation', { name: 'Sessions' }).getByRole('link', { name: 'New session', exact: true }).click()
  await expect(page).toHaveURL(/\/$|\/\?/)
  await expect(page.getByRole('heading', { level: 1 })).toHaveText('What should the agent do?')
  const title = `Write the changelog ${Date.now()}`
  await page.getByRole('textbox', { name: 'First message to the agent' }).fill(title)
  const start = page.getByRole('button', { name: 'Start session' })
  await start.dblclick()
  await expect(page).toHaveURL(/\/sessions\/[^/?]+/)
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(title)
  await expect(page.getByRole('region', { name: 'Messages' })).toContainText(title)
  expect(creates).toHaveLength(1)
  await expect(page.getByRole('navigation', { name: 'Sessions' }).getByRole('link', { name: new RegExp(title) })).toBeVisible()
  // The start page is empty again for the next session.
  await page.getByRole('navigation', { name: 'Sessions' }).getByRole('link', { name: 'New session', exact: true }).click()
  await expect(page.getByRole('textbox', { name: 'First message to the agent' })).toHaveValue('')
})

test('a start with no answer is not repeated by itself; only Start anyway tries again', async ({ page }) => {
  let calls = 0
  await page.route('**/api/sessions/new', async (route) => {
    calls += 1
    if (calls === 1) await route.abort('connectionreset')
    else await route.continue()
  })
  await page.goto('/?ui=new')
  const title = `Lost answer task ${Date.now()}`
  await page.getByRole('textbox', { name: 'First message to the agent' }).fill(title)
  await page.getByRole('button', { name: 'Start session' }).click()
  await expect(page.getByRole('status').filter({ hasText: "Seal didn't confirm that the session was started." })).toBeVisible()
  await expect(page.getByRole('button', { name: 'Start session' })).toBeDisabled()
  await page.getByRole('textbox', { name: 'First message to the agent' }).press('Control+Enter')
  expect(calls).toBe(1)
  await page.getByRole('button', { name: 'Start anyway' }).click()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(title)
  expect(calls).toBe(2)
})

test('the first message of a session started here appears without reloading', async ({ page }) => {
  const title = `First words ${Date.now()}`
  await page.goto('/?ui=new')
  await page.getByRole('textbox', { name: 'First message to the agent' }).fill(title)
  await page.getByRole('button', { name: 'Start session' }).click()
  await expect(page).toHaveURL(/\/sessions\/[^/?]+/)
  const messages = page.getByRole('region', { name: 'Messages' }).getByRole('article')
  await expect(messages.first()).toContainText(title)
  await expect(messages).toHaveCount(2)
  await expect(messages.first()).not.toContainText('Received:')
})

test('a session started here has its title in the page head and the list while its first turn still runs', async ({ page }) => {
  const title = `slow: Title while working ${Date.now()}`
  await page.goto('/?ui=new')
  await page.getByRole('textbox', { name: 'First message to the agent' }).fill(title)
  await page.getByRole('button', { name: 'Start session' }).click()
  await expect(page).toHaveURL(/\/sessions\/[^/?]+/)
  const head = page.locator('.page-head')
  await expect(head.locator('.pill')).toHaveText('Working')
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(title)
  await expect(page.getByRole('navigation', { name: 'Sessions' }).locator('[aria-current=page]')).toContainText(title)
  await expect(head.locator('.pill')).toHaveText('Working')
  await head.getByRole('button', { name: 'Stop this turn' }).click()
  await expect(head.locator('.pill')).toHaveCount(0, { timeout: 15_000 })
})

test('Archive makes the session read-only and moves it to Archived; Restore brings it back', async ({ page }) => {
  const title = `Archive me ${Date.now()}`
  const id = await sessionWithTurn(page, title)
  await replied(page, id)
  const puts: string[] = []
  const tabs: string[] = []
  page.on('request', (r) => {
    if (r.method() === 'PUT' && r.url().endsWith(`/api/sessions/${id}/archived`)) puts.push(r.postData() ?? '')
    if (new URL(r.url()).pathname.startsWith('/api/tabs')) tabs.push(`${r.method()} ${new URL(r.url()).pathname}`)
  })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const head = page.locator('.page-head')
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  await expect(rail.getByRole('link', { name: new RegExp(title) })).toBeVisible()
  await head.getByRole('button', { name: 'Archive' }).click()
  await expect(head.locator('.pill')).toHaveText('Archived')
  await expect(head.getByRole('button', { name: 'Archive' })).toHaveCount(0)
  await expect(page.getByText('This session is archived.')).toBeVisible()
  await expect(page.getByRole('textbox', { name: /Message to/ })).toBeDisabled()
  await expect(page.getByRole('button', { name: 'Send' })).toBeDisabled()
  await expect(rail.getByRole('link', { name: new RegExp(title) })).toHaveCount(0)
  // Seal closed the session's tab itself; the page touched no tab.
  expect(tabs).toEqual([])
  expect((await (await page.request.get('/api/tabs')).json() as { session_id: string | null }[]).some((t) => t.session_id === id)).toBe(false)
  await rail.getByRole('button', { name: /Archived \(\d+\)/ }).click()
  await expect(rail.getByRole('link', { name: new RegExp(title) })).toBeVisible()
  await page.getByRole('button', { name: 'Restore session' }).click()
  await expect(page.getByText('This session is archived.')).toHaveCount(0)
  await expect(head.getByRole('button', { name: 'Archive' })).toBeVisible()
  await expect(page.getByRole('textbox', { name: /Message to/ })).toBeEnabled()
  expect(puts.map((p) => JSON.parse(p))).toEqual([{ archived: true }, { archived: false }])
})

test('Archive while working asks first: Cancel changes nothing, Stop and archive stops the turn and archives', async ({ page }) => {
  const title = `Long job ${Date.now()}`
  const id = await sessionWithTurn(page, title)
  await replied(page, id)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const head = page.locator('.page-head')
  await page.getByRole('textbox', { name: /Message to/ }).fill('slow: write a long report')
  await page.getByRole('button', { name: 'Send' }).click()
  await expect(head.locator('.pill')).toHaveText('Working')
  const writes: string[] = []
  page.on('request', (r) => { if (r.method() !== 'GET') writes.push(`${r.method()} ${new URL(r.url()).pathname}`) })
  await head.getByRole('button', { name: 'Archive' }).click()
  const dialog = page.getByRole('dialog', { name: 'Stop before archiving?' })
  await expect(dialog).toContainText(`"${title}" is working right now.`)
  await expect(dialog).toContainText('The record and the files are kept.')
  await expect(dialog.getByRole('button', { name: 'Cancel' })).toBeFocused()
  await dialog.getByRole('button', { name: 'Cancel' }).click()
  await expect(dialog).toHaveCount(0)
  await expect(head.getByRole('button', { name: 'Archive' })).toBeFocused()
  expect(writes).toEqual([])
  await head.getByRole('button', { name: 'Archive' }).click()
  await dialog.getByRole('button', { name: 'Stop and archive' }).click()
  await expect(head.locator('.pill')).toHaveText('Archived')
  await expect(page.getByText('This session is archived.')).toBeVisible()
  expect(writes.slice(0, 2)).toEqual([`POST /api/sessions/${id}/stop`, `PUT /api/sessions/${id}/archived`])
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/state`)).json()).turn, { timeout: 15_000 }).toBeNull()
})

test('while a turn runs, a working line and "Working since" show; both go when it ends', async ({ page }) => {
  const id = await sessionWithTurn(page, `Status bar check ${Date.now()}`)
  await replied(page, id)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await expect(page.getByText(/Working since/)).toHaveCount(0)
  await page.getByRole('textbox', { name: /Message to/ }).fill('slow: write a long report')
  await page.getByRole('button', { name: 'Send' }).click()
  let startedAt = ''
  await expect.poll(async () => {
    const { turn } = await (await page.request.get(`/api/sessions/${id}/state`)).json() as { turn: { startedAt: string } | null }
    startedAt = turn?.startedAt ?? ''
    return startedAt
  }).not.toBe('')
  const at = new Date(startedAt)
  const hhmm = `${String(at.getHours()).padStart(2, '0')}:${String(at.getMinutes()).padStart(2, '0')}`
  await expect(page.locator('.statusbar')).toContainText(`Working since ${hhmm}`)
  await expect(page.getByText(/is working\. You can stop this turn at any time\./)).toBeVisible()
  await page.locator('.page-head').getByRole('button', { name: 'Stop this turn' }).click()
  await expect(page.getByText(/is working\. You can stop this turn at any time\./)).toHaveCount(0)
  await expect(page.locator('.page-head .pill')).toHaveCount(0, { timeout: 15_000 })
  await expect(page.getByText(/Working since/)).toHaveCount(0)
})

/** The worst gap between the end of the messages and the bottom of the view, and how much they grew, over `frames` drawn frames. */
async function followCheck(page: Page, frames: number): Promise<{ worst: number; grew: number }> {
  return page.getByRole('region', { name: 'Messages' }).evaluate(async (el, n) => {
    const start = el.scrollHeight
    let worst = 0
    for (let i = 0; i < n; i++) {
      await new Promise<void>((r) => requestAnimationFrame(() => { const c = new MessageChannel(); c.port1.onmessage = () => r(); c.port2.postMessage(0) }))
      worst = Math.max(worst, el.scrollHeight - el.clientHeight - el.scrollTop)
    }
    return { worst, grew: el.scrollHeight - start }
  }, frames)
}

test('the transcript follows a reply while it is written', async ({ page }) => {
  const id = await sessionWithTurn(page, `Follow check ${Date.now()}`)
  await replied(page, id)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const region = page.getByRole('region', { name: 'Messages' })
  await expect(region.getByRole('article')).toHaveCount(2)
  await page.getByRole('textbox', { name: /Message to/ }).fill('slow: write a long report')
  await page.getByRole('button', { name: 'Send' }).click()
  await expect.poll(() => region.evaluate((el) => el.scrollHeight > el.clientHeight + 100), { timeout: 30_000 }).toBe(true)
  const { worst, grew } = await followCheck(page, 90)
  expect(grew).toBeGreaterThan(20)
  expect(worst).toBeLessThanOrEqual(1)
  await expect(page.getByRole('button', { name: 'Jump to latest' })).toHaveCount(0)
  await page.locator('.page-head').getByRole('button', { name: 'Stop this turn' }).click()
})

for (const motion of ['no-preference', 'reduce'] as const) {
  test(`reading earlier text stays put while a reply grows, and Jump to latest goes back to following (reduced motion: ${motion})`, async ({ page }) => {
    await page.emulateMedia({ reducedMotion: motion })
    const id = await sessionWithTurn(page, `Reading check ${Date.now()}`)
    await replied(page, id)
    await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
    const region = page.getByRole('region', { name: 'Messages' })
    await page.getByRole('textbox', { name: /Message to/ }).fill('slow: write a long report')
    await page.getByRole('button', { name: 'Send' }).click()
    await expect.poll(() => region.evaluate((el) => el.scrollHeight > el.clientHeight + 300), { timeout: 30_000 }).toBe(true)
    await region.hover()
    await page.mouse.wheel(0, -200)
    const jump = page.getByRole('button', { name: 'Jump to latest' })
    await expect(jump).toBeVisible()
    const first = region.getByRole('article').first()
    const drift = await region.evaluate(async (el) => {
      const row = el.querySelector('article')!
      const top = () => row.getBoundingClientRect().top
      const from = top()
      const height = el.scrollHeight
      let worst = 0
      for (let i = 0; i < 90; i++) {
        await new Promise<void>((r) => requestAnimationFrame(() => r()))
        worst = Math.max(worst, Math.abs(top() - from))
      }
      return { worst, grew: el.scrollHeight - height }
    })
    expect(drift.grew).toBeGreaterThan(20)
    expect(drift.worst).toBeLessThanOrEqual(1)
    await expect(first).toBeVisible()
    await jump.click()
    await expect(jump).toHaveCount(0)
    // With motion the jump takes a few frames; it ends at the end either way.
    await expect.poll(() => region.evaluate((el) => el.scrollHeight - el.clientHeight - el.scrollTop)).toBeLessThanOrEqual(1)
    const { worst } = await followCheck(page, 30)
    expect(worst).toBeLessThanOrEqual(1)
    await page.locator('.page-head').getByRole('button', { name: 'Stop this turn' }).click()
  })
}

test('a reload returns to the place you were reading', async ({ page }) => {
  const id = await sessionWithTurn(page, `Place check ${Date.now()}`)
  await replied(page, id)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const region = page.getByRole('region', { name: 'Messages' })
  await page.getByRole('textbox', { name: /Message to/ }).fill('slow: write a long report')
  await page.getByRole('button', { name: 'Send' }).click()
  await expect.poll(() => region.evaluate((el) => el.scrollHeight > el.clientHeight + 300), { timeout: 30_000 }).toBe(true)
  await region.hover()
  await page.mouse.wheel(0, -100_000)
  await expect.poll(() => region.evaluate((el) => el.scrollTop)).toBe(0)
  await page.mouse.wheel(0, 40)
  await expect(page.getByRole('button', { name: 'Jump to latest' })).toBeVisible()
  const where = () => region.evaluate((el) => {
    const row = el.querySelectorAll('article')[1]!
    return Math.round(row.getBoundingClientRect().top - el.getBoundingClientRect().top)
  })
  await steady(where)
  const before = await where()
  expect(before).toBeLessThan(200)
  await page.reload()
  await expect(region.getByRole('article').nth(2)).toBeVisible()
  await expect.poll(where).toBe(before)
  await expect(page.getByRole('button', { name: 'Jump to latest' })).toBeVisible()
  await page.locator('.page-head').getByRole('button', { name: 'Stop this turn' }).click()
})

test('switching back to a session shows its messages and reading place at once, before any new transcript load finishes', async ({ page }) => {
  const stamp = Date.now()
  const a = await sessionWithTurn(page, `Switch back A ${stamp}`)
  await replied(page, a)
  await sessionWithTurn(page, `Switch back B ${stamp}`)
  await page.goto(`/sessions/${a}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const messages = page.getByRole('region', { name: 'Messages' })
  await expect(messages.getByRole('article')).toHaveCount(2)
  // A short window, so the messages scroll; read from near their top.
  await page.setViewportSize({ width: 1280, height: 420 })
  await expect.poll(() => messages.evaluate((el) => el.scrollHeight > el.clientHeight + 60)).toBe(true)
  await messages.hover()
  await page.mouse.wheel(0, -100_000)
  await expect.poll(() => messages.evaluate((el) => el.scrollTop)).toBe(0)
  await page.mouse.wheel(0, 30)
  const where = () => messages.evaluate((el) => {
    const row = el.querySelectorAll('article')[1]!
    return Math.round(row.getBoundingClientRect().top - el.getBoundingClientRect().top)
  })
  await steady(where)
  const before = await where()
  const count = await messages.getByRole('article').count()
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  await rail.getByRole('link', { name: new RegExp(`Switch back B ${stamp}`) }).click()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(`Switch back B ${stamp}`)
  // From now on a transcript load for A never finishes.
  await page.route(`**/api/sessions/${a}/transcript*`, () => new Promise(() => {}))
  await rail.getByRole('link', { name: new RegExp(`Switch back A ${stamp}`) }).click()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(`Switch back A ${stamp}`)
  await expect(messages.getByRole('article')).toHaveCount(count)
  await expect(messages).toContainText(`Switch back A ${stamp}`)
  await expect.poll(where).toBe(before)
})

test('Alt Down and Alt Up open the next and previous session in the list, never while typing', async ({ page }) => {
  const stamp = Date.now()
  const one = await sessionWithTurn(page, `Keys one ${stamp}`)
  const two = await sessionWithTurn(page, `Keys two ${stamp}`)
  const three = await sessionWithTurn(page, `Keys three ${stamp}`)
  for (const id of [one, two, three]) await replied(page, id)
  // Each one seen, so no unread one is listed above the others.
  for (const id of [one, two]) {
    await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
    await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article')).toHaveCount(2)
  }
  await page.goto(`/sessions/${three}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const heading = page.getByRole('heading', { level: 1 })
  await expect(heading).toHaveText(`Keys three ${stamp}`)
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  // Once their turns have ended the three are idle tabs, listed newest first: three, two, one.
  for (const n of ['one', 'two', 'three']) {
    await expect(rail.getByRole('link', { name: new RegExp(`Keys ${n} ${stamp}`) }).locator('[aria-label="Idle"]')).toBeVisible()
  }
  // Arriving puts the cursor in the empty message box; the keys still work there.
  await expect(page.getByRole('textbox', { name: /Message to/ })).toBeFocused()
  await page.keyboard.press('Alt+ArrowDown')
  await expect(heading).toHaveText(`Keys two ${stamp}`)
  await page.keyboard.press('Alt+ArrowDown')
  await expect(heading).toHaveText(`Keys one ${stamp}`)
  await page.keyboard.press('Alt+ArrowUp')
  await expect(heading).toHaveText(`Keys two ${stamp}`)
  await page.getByRole('textbox', { name: /Message to/ }).fill('a draft')
  await page.keyboard.press('Alt+ArrowDown')
  await page.keyboard.press('Alt+Shift+ArrowDown')
  await expect(heading).toHaveText(`Keys two ${stamp}`)
})

test('a session whose turn ended while another was shown has an unread dot until opened', async ({ page }) => {
  const stamp = Date.now()
  const old = await sessionWithTurn(page, `Unread old ${stamp}`)
  const a = await sessionWithTurn(page, `Unread A ${stamp}`)
  await replied(page, old)
  await replied(page, a)
  // Shown to its end once, so it has nothing new.
  await page.goto(`/sessions/${old}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article')).toHaveCount(2)
  await page.goto(`/sessions/${a}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  await expect(rail.getByRole('link', { name: new RegExp(`Unread old ${stamp}`) }).locator('[aria-label="Idle"]')).toBeVisible()
  await sessionWithTurn(page, `Unread B ${stamp}`)
  const rowB = rail.getByRole('link', { name: new RegExp(`Unread B ${stamp}`) })
  await expect(rowB.locator('[aria-label="Idle, unread"]')).toBeVisible({ timeout: 15_000 })
  await rowB.click()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(`Unread B ${stamp}`)
  await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article')).toHaveCount(2)
  await rail.getByRole('link', { name: new RegExp(`Unread A ${stamp}`) }).click()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(`Unread A ${stamp}`)
  await expect(rowB.locator('[aria-label="Idle"]')).toBeVisible()
  await expect(rail.getByRole('link', { name: new RegExp(`Unread A ${stamp}`) }).locator('[aria-label="Idle, unread"]')).toHaveCount(0)
})

test('a turn that ends while no page of Seal is open still leaves an unread dot', async ({ page }) => {
  const stamp = Date.now()
  const a = await sessionWithTurn(page, `Away A ${stamp}`)
  const b = await sessionWithTurn(page, `Away B ${stamp}`)
  await replied(page, a)
  await replied(page, b)
  await page.goto(`/sessions/${a}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article')).toHaveCount(2)
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  const rowA = rail.getByRole('link', { name: new RegExp(`Away A ${stamp}`) })
  await rail.getByRole('link', { name: new RegExp(`Away B ${stamp}`) }).click()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(`Away B ${stamp}`)
  // Seen to its end, so no dot.
  await expect(rowA.locator('[aria-label="Idle"]')).toBeVisible()
  await page.goto('about:blank')
  expect((await page.request.post(`/api/sessions/${a}/send`, { data: { message: `Away again ${stamp}` } })).ok()).toBe(true)
  await expect.poll(async () => {
    const entries = await (await page.request.get(`/api/sessions/${a}/transcript`)).json()
    return (entries as { direction: string }[]).filter((e) => e.direction === 'response').length
  }).toBe(2)
  await page.goto(`/sessions/${b}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await expect(rowA.locator('[aria-label="Idle, unread"]')).toBeVisible()
  await rowA.click()
  await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article')).toHaveCount(4)
  await rail.getByRole('link', { name: new RegExp(`Away B ${stamp}`) }).click()
  await expect(rowA.locator('[aria-label="Idle"]')).toBeVisible()
})

test("the status bar says the session's token total, live and after a reload", async ({ page }) => {
  const id = await sessionWithTurn(page, `Token figure ${Date.now()}`)
  await replied(page, id)
  const listed = (await (await page.request.get('/api/sessions')).json() as { id: string; tokensUsed: number | null; tokensTotal: number | null }[]).find((s) => s.id === id)
  expect(listed?.tokensTotal).toBeGreaterThan(0)
  const total = listed!.tokensTotal!
  const words = `${total < 1000 ? total : `${(Math.round(total / 100) / 10).toString()}k`} tokens used in total`
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article')).toHaveCount(2)
  const bar = page.locator('.statusbar')
  await expect(bar.getByText(words, { exact: true })).toBeVisible()
  await page.reload()
  await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article')).toHaveCount(2)
  await expect(bar.getByText(words, { exact: true })).toBeVisible()
})

test('while live updates are lost, a working session says it was working when last seen, offers no Stop, and Send is off', async ({ page }) => {
  const id = await sessionWithTurn(page, `Last seen ${Date.now()}`)
  await replied(page, id)
  let refuse = false
  let current: { close(): Promise<void> } | null = null
  await page.routeWebSocket(() => true, (ws) => {
    if (refuse) { void ws.close(); return }
    current = ws
    ws.connectToServer()
  })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const head = page.locator('.page-head')
  const box = page.getByRole('textbox', { name: /Message to/ })
  const send = page.getByRole('button', { name: 'Send', exact: true })
  await box.fill('slow: write a long report')
  await send.click()
  await expect(head.locator('.pill')).toHaveText('Working')
  refuse = true
  await current!.close()
  await expect(head.locator('.pill')).toHaveText(/^Working when last seen, \d\d:\d\d$/)
  await expect(head.getByRole('button', { name: /Stop/ })).toHaveCount(0)
  await expect(page.getByText(/is working\. You can stop this turn/)).toHaveCount(0)
  await expect(page.getByText(/^Shown as of \d\d:\d\d\. This may be out of date\./)).toBeVisible()
  const notice = page.locator('.dock .notice')
  await expect(notice).toContainText('Live updates are disconnected. Reconnecting…')
  await expect(notice).toContainText(/Lost at \d\d:\d\d/)
  await expect(notice).not.toContainText('may still be working')
  await box.fill('one more thing')
  await expect(page.locator('.composer')).toContainText('Sending is off until live updates are back')
  await expect(send).toBeDisabled()
  refuse = false
  await notice.getByRole('button', { name: 'Reconnect now' }).click()
  await expect(head.locator('.pill')).not.toContainText('last seen')
  await expect(page.locator('.composer')).not.toContainText('Sending is off')
  await expect(page.getByText(/^Shown as of/)).toHaveCount(0)
  await expect(box).toHaveValue('one more thing')
  await page.request.post(`/api/sessions/${id}/stop`)
})

test('a Send with no answer keeps its warning while you type; after a reload the draft says it may not have arrived', async ({ page }) => {
  const id = await sessionWithTurn(page, `Lost send ${Date.now()}`)
  await replied(page, id)
  await page.route(`**/api/sessions/${id}/send`, (route) => route.abort('connectionreset'))
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const box = page.getByRole('textbox', { name: /Message to/ })
  const composer = page.locator('.composer')
  await box.fill('Did this arrive?')
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  await expect(composer).toContainText("Couldn't confirm the message arrived.")
  await box.press('End')
  await box.pressSequentially(' Asking again.')
  await expect(composer).toContainText("Couldn't confirm the message arrived.")
  await page.reload()
  await expect(box).toHaveValue('Did this arrive? Asking again.')
  await expect(composer).toContainText("The last Send may not have arrived.")
  await composer.getByRole('button', { name: 'Dismiss' }).click()
  await expect(composer).not.toContainText('may not have arrived')
  await page.reload()
  await expect(box).toHaveValue('Did this arrive? Asking again.')
  await expect(composer).not.toContainText('may not have arrived')
})

test('text typed while Send is on its way stays in the box; only the sent text is removed', async ({ page }) => {
  const id = await sessionWithTurn(page, `Typing while sending ${Date.now()}`)
  await replied(page, id)
  let release!: () => void
  const held = new Promise<void>((r) => (release = r))
  await page.route(`**/api/sessions/${id}/send`, async (route) => { await held; await route.continue() })
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const box = page.getByRole('textbox', { name: /Message to/ })
  await box.fill('First part.')
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  await expect(page.getByRole('button', { name: 'Sending' })).toBeVisible()
  await box.press('End')
  await box.pressSequentially(' Second part.')
  release()
  await expect(page.getByRole('button', { name: 'Send', exact: true })).toBeVisible()
  await expect(box).toHaveValue('Second part.')
  await expect(page.getByRole('region', { name: 'Messages' })).toContainText('First part.')
})

test('without an agent, the session page calls the one answering Seal everywhere', async ({ page }) => {
  const id = await sessionWithTurn(page, `Agent name ${Date.now()}`)
  await replied(page, id)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const messages = page.getByRole('region', { name: 'Messages' }).getByRole('article')
  await expect(messages.nth(1).locator('.msg-meta')).toContainText('Seal')
  const box = page.getByRole('textbox', { name: 'Message to Seal' })
  await expect(box).toHaveAttribute('placeholder', 'Message Seal…')
  await page.goto('/?ui=new')
  await expect(page.getByRole('combobox', { name: 'Agent' }).locator('option:checked')).toHaveText('Seal')
  await page.goto('/settings/agents?ui=new')
  await expect(page.getByRole('main', { name: 'Settings' })).toContainText('Until then, new sessions use Seal without an agent.')
})

test('the session message box says how to send, and Ctrl Enter sends', async ({ page }) => {
  const id = await sessionWithTurn(page, `Send hint ${Date.now()}`)
  await replied(page, id)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const composer = page.locator('.composer')
  await expect(composer).toContainText('Ctrl Enter sends')
  const box = page.getByRole('textbox', { name: /Message to/ })
  await box.fill('Sent with the keys')
  await box.press('Control+Enter')
  await expect(box).toHaveValue('')
  await expect(page.getByRole('region', { name: 'Messages' })).toContainText('Sent with the keys')
})

test('message times are the same live and after a reload', async ({ page }) => {
  const id = await sessionWithTurn(page, `Times ${Date.now()}`)
  await replied(page, id)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const box = page.getByRole('textbox', { name: /Message to/ })
  await box.fill('Second message for the times')
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  const messages = page.getByRole('region', { name: 'Messages' }).getByRole('article')
  await expect(messages).toHaveCount(4)
  await expect(messages.nth(3).locator('[aria-busy="true"]')).toHaveCount(0)
  const times = () => messages.locator('.msg-meta time').evaluateAll((els) => els.map((e) => e.getAttribute('datetime')))
  const live = await times()
  expect(live).toHaveLength(4)
  await page.reload()
  await expect(messages).toHaveCount(4)
  expect(await times()).toEqual(live)
})

// ── Attachments ─────────────────────────────────────────────────────────

test.describe('attaching files to a message', () => {
  /** A 1×1 PNG: real image bytes, so Seal takes it as an image. */
  const PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='
  const box = (page: Page) => page.locator('.composer')
  const chips = (page: Page) => page.getByRole('list', { name: 'Attached files' }).getByRole('listitem')

  /** Drops files made in the page onto the message box, as a person dragging them from the desktop would. */
  async function drop(page: Page, files: { name: string; type: string; base64?: string; text?: string; size?: number }[]): Promise<void> {
    const dt = await page.evaluateHandle((specs) => {
      const t = new DataTransfer()
      for (const f of specs) {
        const bytes = f.base64 !== undefined ? Uint8Array.from(atob(f.base64), (c) => c.charCodeAt(0))
          : f.size !== undefined ? new Uint8Array(f.size) : new TextEncoder().encode(f.text ?? '')
        t.items.add(new File([bytes], f.name, { type: f.type }))
      }
      return t
    }, files)
    await box(page).dispatchEvent('dragenter', { dataTransfer: dt })
    await expect(box(page).locator('.drop-zone')).toContainText('Drop files to attach them')
    await box(page).dispatchEvent('drop', { dataTransfer: dt })
    await expect(box(page).locator('.drop-zone')).toHaveCount(0)
  }

  async function emptySession(page: Page): Promise<string> {
    const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
    return created.session_id as string
  }

  test('dropped image and text file go with the message and show in the transcript; a model without images fails the turn plainly', async ({ page }) => {
    const id = await emptySession(page)
    const sends: string[] = []
    page.on('request', (r) => { if (r.url().endsWith('/send')) sends.push(r.postData() ?? '') })
    await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
    await drop(page, [{ name: 'dot.png', type: 'image/png', base64: PNG }, { name: 'notes.txt', type: 'text/plain', text: 'remember the milk' }])
    await expect(chips(page)).toHaveCount(2)
    await expect(chips(page).nth(0)).toContainText('dot.png')
    await expect(chips(page).nth(0)).toContainText(/Image · Ready/)
    await expect(chips(page).nth(1)).toContainText(/17 B · File · Ready/)
    await expect(box(page)).toContainText('Images go to ollama.')
    await page.getByRole('textbox', { name: /Message to/ }).fill('Look at these')
    await page.getByRole('button', { name: 'Send' }).click()
    await expect(chips(page)).toHaveCount(0)
    const body = JSON.parse(sends[0]!) as { message: string; attachments: string[] }
    expect(body.message).toBe('Look at these')
    expect(body.attachments).toHaveLength(2)

    const mine = page.getByRole('region', { name: 'Messages' }).getByRole('article').filter({ hasText: 'Look at these' })
    const thumb = mine.getByRole('img', { name: 'dot.png' })
    await expect(thumb).toBeVisible()
    await expect.poll(() => thumb.evaluate((img: HTMLImageElement) => img.complete && img.naturalWidth)).toBe(1)
    const preview = await page.request.get(await thumb.getAttribute('src') ?? '')
    expect(preview.headers()['content-type']).toBe('image/png')
    expect(preview.headers()['x-content-type-options']).toBe('nosniff')
    await expect(mine.locator('[data-attachment=file]')).toContainText('notes.txt')
    const download = mine.getByRole('link', { name: 'Download notes.txt' })
    const saved = await page.request.get(await download.getAttribute('href') ?? '')
    expect(await saved.text()).toBe('remember the milk')

    // The stand-in Ollama model has no vision, so the turn fails with a fixed sentence once it is recorded.
    await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/transcript`)).text()).includes('"failure"'), { timeout: 20_000 }).toBe(true)
    await expect(page.getByRole('region', { name: 'Messages' })).toContainText('This model does not accept images.')
  })

  test('an image in the transcript opens large in a viewer that steps through the message\'s images and gives focus back', async ({ page }) => {
    const id = await emptySession(page)
    await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
    await drop(page, [{ name: 'one.png', type: 'image/png', base64: PNG }, { name: 'two.png', type: 'image/png', base64: PNG }])
    await expect(chips(page)).toHaveCount(2)
    await page.getByRole('textbox', { name: /Message to/ }).fill('Two pictures')
    await page.getByRole('button', { name: 'Send' }).click()
    const mine = page.getByRole('region', { name: 'Messages' }).getByRole('article').filter({ hasText: 'Two pictures' })
    await expect(mine.getByRole('img', { name: 'two.png' })).toBeVisible()

    await mine.getByRole('link', { name: 'View one.png' }).focus()
    await page.keyboard.press('Enter')
    const viewer = page.getByRole('dialog', { name: 'one.png' })
    await expect(viewer).toContainText('1 of 2')
    await expect(viewer.getByRole('button', { name: 'Close' })).toBeFocused()
    await expect.poll(() => viewer.getByRole('img', { name: 'one.png' }).evaluate((img: HTMLImageElement) => img.complete && img.naturalWidth)).toBe(1)
    expect(await viewer.getByRole('link', { name: 'Download one.png' }).getAttribute('download')).toBe('one.png')
    expect(await viewer.getByRole('link', { name: 'Open one.png in a new tab' }).getAttribute('target')).toBe('_blank')
    // Focus stays in the viewer.
    for (let i = 0; i < 6; i++) await page.keyboard.press('Tab')
    expect(await viewer.evaluate((d) => d.contains(document.activeElement))).toBe(true)

    await page.keyboard.press('ArrowRight')
    await expect(page.getByRole('dialog', { name: 'two.png' })).toContainText('2 of 2')
    // A click beside the image closes it; focus is back on the thumbnail of the image last shown.
    const size = page.viewportSize()!
    await page.mouse.click(8, size.height - 8)
    await expect(page.getByRole('dialog')).toHaveCount(0)
    await expect(mine.getByRole('link', { name: 'View two.png' })).toBeFocused()
    await page.keyboard.press('Enter')
    await page.keyboard.press('Escape')
    await expect(page.getByRole('dialog')).toHaveCount(0)
  })

  test('a pasted image becomes an attachment', async ({ page }) => {
    const id = await emptySession(page)
    await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
    const text = page.getByRole('textbox', { name: /Message to/ })
    await text.evaluate((el, b64) => {
      const t = new DataTransfer()
      t.items.add(new File([Uint8Array.from(atob(b64), (c) => c.charCodeAt(0))], 'image.png', { type: 'image/png' }))
      el.dispatchEvent(new ClipboardEvent('paste', { clipboardData: t, bubbles: true, cancelable: true }))
    }, PNG)
    await expect(chips(page)).toHaveCount(1)
    await expect(chips(page).first()).toContainText(/image\.png.*Image · Ready/)
    await expect(text).toHaveValue('')
  })

  test('a file over the limit is refused before any upload, and the box says why', async ({ page }) => {
    const id = await emptySession(page)
    const uploads: string[] = []
    page.on('request', (r) => { if (r.url().includes('/api/sessions/') && r.url().includes('/attachments')) uploads.push(r.url()) })
    await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
    await drop(page, [{ name: 'huge.bin', type: 'application/octet-stream', size: 20 * 1024 * 1024 + 1 }])
    await expect(box(page)).toContainText('huge.bin is larger than 20 MB, so it was not added.')
    await expect(chips(page)).toHaveCount(0)
    expect(uploads).toEqual([])
  })

  test('an upload whose answer is lost is retried under the same upload id and stored once', async ({ page }) => {
    const id = await emptySession(page)
    const seen: { uploadId: string; answer: string }[] = []
    let first = true
    await page.route(`**/api/sessions/${id}/attachments?*`, async (route) => {
      const uploadId = new URL(route.request().url()).searchParams.get('uploadId') ?? ''
      const res = await route.fetch()
      const answer = ((await res.json()) as { attachmentId: string }).attachmentId
      seen.push({ uploadId, answer })
      if (first) { first = false; await route.abort('connectionreset') } else await route.fulfill({ response: res })
    })
    await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
    await drop(page, [{ name: 'once.txt', type: 'text/plain', text: 'only once' }])
    await expect(chips(page).first()).toContainText('Not confirmed')
    await expect(box(page)).toContainText("Couldn't confirm the upload. Retry is safe: the file is not stored twice.")
    await expect(page.getByRole('button', { name: 'Send' })).toBeDisabled()
    await page.getByRole('button', { name: 'Retry once.txt' }).click()
    await expect(chips(page).first()).toContainText('Ready')
    expect(seen).toHaveLength(2)
    expect(seen[1]!.uploadId).toBe(seen[0]!.uploadId)
    expect(seen[1]!.answer).toBe(seen[0]!.answer)
    await page.getByRole('button', { name: 'Send' }).click()
    await expect(chips(page)).toHaveCount(0)
    await expect(page.getByRole('region', { name: 'Messages' }).locator('[data-attachment=file]')).toHaveCount(1)
  })

  test('an image attached on the start page reaches an OpenAI-compatible provider as a data URL', async ({ page }) => {
    const openai = process.env.SEAL_E2E_OPENAI_URL
    if (!openai) throw new Error('SEAL_E2E_OPENAI_URL is not set; run through playwright test')
    const mock = openai.replace(/\/v1$/, '')
    const name = `vision-${Date.now().toString(36)}`
    const made = await page.request.post('/api/providers', {
      data: { name, type: 'openai-compatible', base_url: openai, api_key: 'good-key', default_model: 'mock-gpt', models: ['mock-gpt'] },
    })
    expect(made.status()).toBe(201)
    const before = ((await (await page.request.get(`${mock}/_mock/requests`)).json()) as unknown[]).length
    await page.goto('/?ui=new')
    await chooseModel(page, name, 'mock-gpt')
    const title = `Describe this picture ${Date.now()}`
    await page.getByRole('textbox', { name: 'First message to the agent' }).fill(title)
    await page.locator('input[type=file][multiple]').setInputFiles({ name: 'dot.png', mimeType: 'image/png', buffer: Buffer.from(PNG, 'base64') })
    await expect(chips(page).first()).toContainText(/dot\.png.*Uploads on start/)
    await expect(box(page)).toContainText(`Images go to ${name}.`)
    await page.getByRole('button', { name: 'Start session' }).click()
    await expect(page).toHaveURL(/\/sessions\/[^/?]+/)
    await expect(page.getByRole('region', { name: 'Messages' }).getByRole('img', { name: 'dot.png' })).toBeVisible()
    await expect(page.getByRole('region', { name: 'Messages' })).toContainText('The OpenAI-compatible stand-in answered this turn.', { timeout: 20_000 })
    await expect.poll(async () => {
      const seen = ((await (await page.request.get(`${mock}/_mock/requests`)).json()) as { path: string; images?: string[] }[]).slice(before)
      return seen.filter((r) => r.path === '/v1/chat/completions').flatMap((r) => r.images ?? [])
    }, { timeout: 20_000 }).toContainEqual(expect.stringMatching(/^data:image\/png;base64,iVBORw0KGgo/))
  })
})
