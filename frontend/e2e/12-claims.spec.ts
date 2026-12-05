import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'
import { FAKE_MODEL } from './fake-ollama'
import { expectListFollowsHead, openSession } from './sameFacts'

/**
 * Every claim can turn false. For each status the new app states as a fact,
 * a test first sees the claim, then makes the fact false and expects the
 * words to change on the open page, without a reload.
 *
 * Rows marked (fixme) are claims that do not turn false today; their tests
 * are written for the right behaviour and marked test.fixme.
 *
 * | Claim (where)                                   | Made false by                                     | Test                                     |
 * |-------------------------------------------------|---------------------------------------------------|------------------------------------------|
 * | "Working" pill, "Working since" (session)       | the turn ends by itself                           | here                                     |
 * | "Waiting for you" pill, question card (session) | the question is answered in another tab           | here                                     |
 * | "Failed" pill (session)                         | the next turn succeeds                            | here                                     |
 * | "Stopping" pill (session)                       | Seal has ended the turn                           | 10-same-facts: stopping                  |
 * | session list group and icon                     | each of the above                                 | here, through expectListFollowsHead      |
 * | "N tokens used" (status bar)                    | another turn uses more tokens                     | here                                     |
 * | "Connected" (top bar)                           | the live connection drops                         | 03-new-app: the top bar says whether ... |
 * | health text, e.g. "All systems ready" (top bar) | a turn fails at the provider; then one succeeds   | here                                     |
 * | "Vault is locked" (top bar)                     | the vault opens (no way to lock it from a test)   | ui: HealthButton.test.tsx                |
 * | "Saved HH:MM" (settings editor)                 | the item is edited again                          | here                                     |
 * | "answered" provider test result (settings)      | the provider is saved with an address that fails  | here                                     |
 * | "Running" provider pill (settings)              | the address is changed and saved on the page      | here                                     |
 * | "Running" provider pill (settings)              | the address is changed from another tab           | here                                     |
 * | "Vault locked" provider pill (settings)         | the vault is reopened                             | here                                     |
 * | "On" schedule pill (automation)                 | the schedule is switched off on the page          | 05-automation: Enabled switches ...      |
 * | "On" schedule pill (automation)                 | the schedule is switched off from another tab     | here                                     |
 * | "Ready" attachment chip (message box)           | the file is sent                                  | 03-new-app: an upload whose answer ...   |
 * | "Reconnecting" / "Disconnected since" notice    | the connection is back                            | 03-new-app: the top bar says whether ... |
 */

const stamp = () => `${Date.now().toString(36)}${Math.floor(Math.random() * 1000)}`
const head = (page: Page) => page.locator('.page-head')
const settings = (page: Page) => page.getByRole('main', { name: 'Settings' })

async function turnEnded(page: Page, id: string): Promise<void> {
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/state`)).json()).turn, { timeout: 30_000 }).toBeNull()
}

async function responses(page: Page, id: string): Promise<number> {
  const entries = (await (await page.request.get(`/api/sessions/${id}/transcript`)).json()) as { direction: string }[]
  return entries.filter((e) => e.direction === 'response').length
}

/** A session on the Ollama stand-in with one finished turn, opened in `page`. */
async function openedSession(page: Page, title: string): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: { provider: 'ollama', model: FAKE_MODEL } })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: title } })).ok()).toBe(true)
  await expect.poll(() => responses(page, id), { timeout: 30_000 }).toBe(1)
  await turnEnded(page, id)
  await openSession(page, id)
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(title)
  return id
}

async function send(page: Page, text: string): Promise<void> {
  await page.getByRole('textbox', { name: /Message to/ }).fill(text)
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  await expect(page.getByRole('textbox', { name: /Message to/ })).toHaveValue('')
}

/** Counts the page's own loads from now on, so a test can show nothing was reloaded. */
function countLoads(page: Page): () => number {
  let n = 0
  page.on('framenavigated', (f) => { if (f === page.mainFrame()) n += 1 })
  return () => n
}

test.describe('session', () => {
  test('"Working" goes once the turn ends by itself, and so does "Working since"', async ({ page }) => {
    const id = await openedSession(page, `Claim working ${stamp()}`)
    const loads = countLoads(page)
    // The turn is short, so every pill and status line the page shows is recorded.
    await page.evaluate(() => {
      const seen: string[] = []
      ;(window as unknown as { shown: string[] }).shown = seen
      const look = () => {
        const pill = document.querySelector('.page-head .pill')?.textContent?.trim() || '-'
        const bar = document.querySelector('.statusbar')?.textContent?.includes('Working since') ? 'since' : '-'
        const now = `${pill} ${bar}`
        if (seen[seen.length - 1] !== now) seen.push(now)
      }
      look()
      new MutationObserver(look).observe(document.body, { subtree: true, childList: true, characterData: true })
    })
    await send(page, 'Summarise the open issues')
    await turnEnded(page, id)
    await expect(page.locator('section.transcript [aria-busy="true"]')).toHaveCount(0)
    await expect(head(page).locator('.pill')).toHaveCount(0)
    await expect(page.locator('.statusbar')).not.toContainText('Working since')
    await expect(head(page).getByRole('button', { name: 'Stop this turn' })).toHaveCount(0)
    const shown = await page.evaluate(() => (window as unknown as { shown: string[] }).shown)
    expect(shown, 'the page said Working while the turn ran').toContain('Working since')
    expect(shown.at(-1)).toBe('- -')
    await expectListFollowsHead(page, id)
    expect(loads()).toBe(0)
  })

  test('"Waiting for you" goes once the question is answered in another tab', async ({ page }) => {
    const id = await openedSession(page, `Claim waiting ${stamp()}`)
    await send(page, 'ask: Merge the release branch? | Yes | No')
    const card = page.getByRole('region', { name: 'Question' })
    await expect(card).toContainText('Merge the release branch?')
    await expect(head(page).locator('.pill')).toHaveText('Waiting for you')
    await expectListFollowsHead(page, id)
    const loads = countLoads(page)
    const other = await page.context().newPage()
    try {
      await openSession(other, id)
      await other.getByRole('region', { name: 'Question' }).getByRole('button', { name: 'Yes' }).click()
      await expect(card).toHaveCount(0)
      // Asserts "no pill says Waiting for you", not ".pill says something
      // else". The head renders no pill at all once the turn ends (idle is
      // pill-free by design), so not.toHaveText fails on an absent element
      // with "element(s) not found" — a race between the other tab's answer
      // and this page catching up, not a wrong pill.
      await expect(head(page).locator('.pill', { hasText: 'Waiting for you' })).toHaveCount(0)
      await turnEnded(page, id)
      await expect(head(page).locator('.pill')).toHaveCount(0)
      await expect(page.locator('.composer')).not.toContainText('Answer the question above first.')
      await expectListFollowsHead(page, id)
      expect(loads()).toBe(0)
    } finally {
      await other.close()
    }
  })

  test('"Failed" goes once the next turn succeeds', async ({ page }) => {
    const id = await openedSession(page, `Claim failed ${stamp()}`)
    await send(page, 'fail: tidy the changelog')
    await expect(head(page).locator('.pill')).toHaveText('Failed', { timeout: 30_000 })
    await turnEnded(page, id)
    await expectListFollowsHead(page, id)
    const loads = countLoads(page)
    await send(page, 'Try the changelog again')
    await expect(page.locator('section.transcript article').last()).toContainText('Received:', { timeout: 30_000 })
    await turnEnded(page, id)
    await expect(head(page).locator('.pill')).toHaveCount(0)
    await expectListFollowsHead(page, id)
    expect(loads()).toBe(0)
    // A reload does not bring it back: the server no longer lists it as failed.
    const lists = (await (await page.request.get('/api/lists')).json()) as { failedSessionIds?: string[] }
    expect(lists.failedSessionIds ?? []).not.toContain(id)
    await openSession(page, id)
    await expect(head(page).locator('.pill')).toHaveCount(0)
    await expectListFollowsHead(page, id)
  })

  // The archived pill is gone, so the claim it used to make is replaced by the
  // one the status adds: a change made from elsewhere reaches this page and the
  // rail without a reload, and does NOT make the page read-only.
  test('a status set from another client reaches the page and the rail without a reload', async ({ page }) => {
    const id = await openedSession(page, `Claim status ${stamp()}`)
    await expect(page.getByRole('textbox', { name: /Message to/ })).toBeEnabled()
    const loads = countLoads(page)
    expect((await page.request.put(`/api/sessions/${id}/status`, { data: { status: 'done' } })).ok()).toBe(true)
    await expect(page.getByRole('button', { name: /Change status for .*currently Done/ })).toBeVisible()
    // Requirement 7 still holds: no read-only state came with it.
    await expect(page.getByRole('textbox', { name: /Message to/ })).toBeEnabled()
    await expect(page.getByText(/Restore/)).toHaveCount(0)
    // NOT expectListFollowsHead: the session is now parked, so its row lives in
    // the collapsed Done fold and belongs to no open group — "list shows null"
    // is the correct agreement there, and that is a different helper's job.
    expect(loads()).toBe(0)
  })

  test('"N tokens used" follows the next turn without a reload', async ({ page }) => {
    const id = await openedSession(page, `Claim tokens ${stamp()}`)
    const total = async () => ((await (await page.request.get('/api/sessions')).json()) as { id: string; tokensTotal: number | null }[]).find((s) => s.id === id)?.tokensTotal ?? null
    const words = (n: number) => `${n < 1000 ? n : `${(Math.round(n / 100) / 10).toString()}k`} tokens used in total`
    const before = await total()
    expect(before).toBeGreaterThan(0)
    const bar = page.locator('.statusbar')
    await expect(bar.getByText(words(before!), { exact: true })).toBeVisible()
    const loads = countLoads(page)
    await send(page, 'One more summary please')
    await expect.poll(() => responses(page, id), { timeout: 30_000 }).toBe(2)
    await turnEnded(page, id)
    await expect.poll(total).toBeGreaterThan(before!)
    await expect(bar.getByText(words((await total())!), { exact: true })).toBeVisible()
    expect(loads()).toBe(0)
  })
})

test('the top bar health follows a provider failure, and goes back once the provider answers', async ({ page }) => {
  const id = await openedSession(page, `Claim health ${stamp()}`)
  const health = page.locator('.topbar .health')
  // A turn just succeeded, so the provider is fine; whatever else the
  // worker's gateway has (a channel, a schedule) is said here too.
  await expect(health).not.toHaveText(/^(Connecting|Reconnecting)/)
  const before = (await health.textContent())?.trim() ?? ''
  const count = /^(\d+) things? needs? attention$/.exec(before)
  const after = `${count ? Number(count[1]) + 1 : 1} ${count ? 'things need' : 'thing needs'} attention`
  const loads = countLoads(page)
  await send(page, 'fail: deploy to staging')
  await expect(head(page).locator('.pill')).toHaveText('Failed', { timeout: 30_000 })
  await expect(health).toHaveText(after)
  await send(page, 'Deploy to staging')
  await expect.poll(() => responses(page, id), { timeout: 30_000 }).toBe(2)
  await turnEnded(page, id)
  await expect(health).toHaveText(before)
  expect(loads()).toBe(0)
})

test.describe('settings', () => {
  test('"Saved" goes as soon as the item is edited again', async ({ page }) => {
    const id = `e2e-claim-${stamp()}`
    expect((await page.request.post('/api/skills', { data: { id, group: null, description: 'Claim check', body: 'First rules' } })).ok()).toBe(true)
    await page.goto('/settings/skills?ui=new')
    await settings(page).getByRole('region', { name: 'Skills' }).getByRole('button', { name: new RegExp(id) }).click()
    const instructions = page.getByLabel('Instructions')
    await instructions.fill('Second rules')
    await settings(page).getByRole('button', { name: 'Save changes' }).click()
    const status = settings(page).getByRole('status')
    await expect(status).toHaveText(/^Saved \d\d:\d\d$/)
    await instructions.fill('Third rules')
    await expect(status).not.toContainText('Saved')
    await expect(status).toContainText('not saved yet')
  })

  /** Opens the Ollama provider in settings; returns its saved address. */
  async function openOllama(page: Page): Promise<string> {
    await page.goto('/settings/providers?ui=new')
    await settings(page).getByRole('region', { name: 'Providers' }).getByRole('button', { name: /Ollama \(local\)/ }).click()
    const address = await page.getByLabel('Address').inputValue()
    expect(address).not.toBe('')
    return address
  }

  const ollamaRow = (page: Page) => settings(page).getByRole('region', { name: 'Providers' }).getByRole('button', { name: /Ollama \(local\)/ })

  test('a test result "answered" goes once the provider is saved with an address nothing answers on', async ({ page }) => {
    const address = await openOllama(page)
    const status = settings(page).locator('.editor-status')
    try {
      await settings(page).getByRole('button', { name: 'Test connection' }).click()
      await expect(status).toContainText('Ollama (local) answered', { timeout: 20_000 })
      await page.getByLabel('Address').fill('http://127.0.0.1:9')
      await settings(page).getByRole('button', { name: 'Save changes' }).click()
      await expect(status).toContainText('Saved')
      await expect(settings(page)).not.toContainText('answered')
    } finally {
      await page.request.put('/api/providers/ollama', { data: { base_url: address } })
    }
  })

  test('"Running" goes once the provider is saved with an address nothing answers on', async ({ page }) => {
    const address = await openOllama(page)
    await expect(ollamaRow(page)).toContainText('Running')
    try {
      await page.getByLabel('Address').fill('http://127.0.0.1:9')
      await settings(page).getByRole('button', { name: 'Save changes' }).click()
      await expect(settings(page).locator('.editor-status')).toContainText('Saved')
      await expect(ollamaRow(page)).not.toContainText('Running')
      await expect(settings(page).locator('.editor .page-head')).not.toContainText('Running')
    } finally {
      await page.request.put('/api/providers/ollama', { data: { base_url: address } })
    }
  })

  test('"Running" goes once another tab points the provider at an address nothing answers on', async ({ page }) => {
    const address = await openOllama(page)
    await expect(ollamaRow(page)).toContainText('Running')
    try {
      expect((await page.request.put('/api/providers/ollama', { data: { base_url: 'http://127.0.0.1:9' } })).ok()).toBe(true)
      await expect(ollamaRow(page)).not.toContainText('Running', { timeout: 10_000 })
    } finally {
      await page.request.put('/api/providers/ollama', { data: { base_url: address } })
    }
  })

  test('"Vault locked" goes once the vault is reopened', async ({ page }) => {
    let locked = true
    await page.route('**/api/providers/all', async (route) => {
      const res = await route.fetch()
      const rows = (await res.json()) as { name: string; authStatus: string }[]
      await route.fulfill({ response: res, json: locked ? rows.map((r) => (r.name === 'openai' ? { ...r, authStatus: 'vault-locked' } : r)) : rows })
    })
    await page.route('**/api/setup/vault/reopen', (route) => { locked = false; return route.fulfill({ status: 200, contentType: 'application/json', body: '{}' }) })
    await page.goto('/settings/providers?ui=new')
    const list = settings(page).getByRole('region', { name: 'Providers' })
    const row = list.getByRole('button', { name: /^OpenAI/ }).first()
    await expect(row).toContainText('Vault locked')
    await row.click()
    const card = settings(page).getByRole('alert').filter({ hasText: 'The vault is locked' })
    await card.getByRole('button', { name: 'Reopen the vault' }).click()
    // Unlocked, OpenAI has no key here, so it leaves the list of set-up providers.
    await expect(list).not.toContainText('Vault locked')
    await expect(list.getByRole('button', { name: /^OpenAI/ })).toHaveCount(0)
    await expect(card).toHaveCount(0)
  })
})

test('a schedule\'s "On" goes once another tab switches it off', async ({ page }) => {
  const name = `e2e-claim-${stamp()}`
  const made = await page.request.post('/api/cron', { data: { name, schedule: '0 3 * * *', prompt: 'Check the dependencies.', enabled: true } })
  expect(made.ok()).toBe(true)
  const id = ((await made.json()) as { id: string }).id
  await page.goto('/automation/schedules?ui=new')
  const row = page.getByRole('main', { name: 'Automation' }).getByRole('region', { name: 'Schedules' }).getByRole('button', { name: new RegExp(name) })
  await expect(row).toContainText('On')
  expect((await page.request.put(`/api/cron/${id}`, { data: { enabled: false } })).ok()).toBe(true)
  await expect(row).toContainText('Off', { timeout: 10_000 })
})
