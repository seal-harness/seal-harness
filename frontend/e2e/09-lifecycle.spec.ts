import { test, expect, type Browser, type BrowserContext, type Page } from '@playwright/test'
import { readFile } from 'node:fs/promises'
import { join } from 'node:path'
import type { Server } from 'node:http'
import { FAKE_MODEL, startFakeOllama } from './fake-ollama'
import { GOOD_KEY, startFakeOpenAI, type FakeOpenAI } from './fake-openai'
import { freePort, ownGateway, type OwnGateway } from './lifecycleGateway'
import { addVirtualPasskey } from './passkey'
import { allRows, expectSameFacts, openSession, settled } from './sameFacts'

/**
 * The gateway's life while a page is open: a restart (sign-in lost, or kept),
 * a crash in the middle of a turn, and a reconnect that missed more than the
 * stream replays. Each runs against a gateway of this spec's own (on a free
 * port), which it stops and starts; the workers' gateways stay untouched.
 * The tests of a group share their gateway and page, so a group runs in one
 * worker, in order.
 */

test.setTimeout(180_000)

let ollama: { url: string; server: Server }
let openai: FakeOpenAI

test.beforeAll(async () => {
  ollama = await startFakeOllama()
  openai = await startFakeOpenAI()
})
test.afterAll(async () => {
  ollama.server.close()
  await openai?.close()
})

const stamp = () => `${Date.now().toString(36)}${Math.floor(Math.random() * 1000)}`

/** First-run setup through the page: a passkey when the gateway asks for one, a local vault, the Ollama stand-in. */
async function setUp(page: Page, gw: OwnGateway): Promise<void> {
  const token = gw.home && (await readFile(join(gw.home, 'state', 'enrollment-token'), 'utf8').catch(() => '')).trim()
  await page.goto(`/${token ? `#enroll=${token}` : ''}`)
  const protect = page.getByRole('heading', { level: 1, name: 'Protect this page' })
  const vault = page.getByRole('heading', { level: 1, name: 'Create your vault' })
  await expect(protect.or(vault)).toBeVisible({ timeout: 30_000 })
  if (await protect.isVisible()) await page.getByRole('button', { name: 'Register a passkey' }).click()
  await expect(vault).toBeVisible({ timeout: 30_000 })
  await page.getByRole('button', { name: 'Create vault' }).click()
  await expect(page.getByRole('heading', { level: 1, name: 'Choose a provider' })).toBeVisible({ timeout: 30_000 })
  await page.getByRole('radio', { name: /^ollama \(local\)/i }).check()
  await page.getByRole('button', { name: 'Use Ollama (local) and test' }).click()
  await expect(page.getByText('Connected to Ollama (local)')).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Continue', exact: true }).click()
  // Two optional steps follow: the machine step, then the repository step.
  await expect(page.getByRole('heading', { level: 1, name: 'Add a machine' })).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Not now' }).click()
  await expect(page.getByRole('heading', { level: 1, name: 'Add a repository' })).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Not now' }).click()
  await page.getByRole('button', { name: 'Open Seal without sending' }).click()
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })
}

/** A browser context of its own for the gateway, with a page that went through setup. */
async function signedIn(browser: Browser, gw: OwnGateway): Promise<{ context: BrowserContext; page: Page }> {
  const context = await browser.newContext({ baseURL: gw.url })
  const page = await context.newPage()
  await addVirtualPasskey(page)
  await setUp(page, gw)
  return { context, page }
}

async function turnEnded(page: Page, id: string): Promise<void> {
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/state`)).json()).turn, { timeout: 30_000 }).toBeNull()
}

/** A session with one finished turn, made through the API. */
async function sessionWithReply(page: Page, title: string): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: { provider: 'ollama', model: FAKE_MODEL } })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: title } })).ok()).toBe(true)
  await expect.poll(async () => {
    const entries = (await (await page.request.get(`/api/sessions/${id}/transcript`)).json()) as { direction: string }[]
    return entries.some((e) => e.direction === 'response')
  }, { timeout: 30_000 }).toBe(true)
  await turnEnded(page, id)
  return id
}

const box = (page: Page) => page.getByRole('textbox', { name: /Message to/ })

test.describe('with passkeys: a restart loses the sign-in', () => {
  test.describe.configure({ mode: 'default' })
  let gw: OwnGateway
  test.beforeAll(async () => {
    gw = await ownGateway(await freePort(), { access: 'passkey', ollama: ollama.url })
    await gw.start()
  })
  test.afterAll(async () => { await gw?.dispose() })

  test('the open page goes to the sign-in screen, and signing in again keeps the draft', async ({ browser }) => {
    const { context, page } = await signedIn(browser, gw)
    try {
      const id = await sessionWithReply(page, `Restart sign-in ${stamp()}`)
      await openSession(page, id)
      await box(page).fill('half a thought')
      await gw.stop()
      await gw.start()
      // The gateway forgot every sign-in: the page says so with one sign-in screen,
      // not a reconnect loop with "Sign in again" beside every action.
      await expect(page.getByRole('heading', { name: 'Sign in to Seal Harness' })).toBeVisible({ timeout: 30_000 })
      await expect(page.getByText(/Reconnecting/)).toHaveCount(0)
      await page.getByRole('button', { name: 'Sign in with a passkey' }).click()
      await expect(page.getByRole('main', { name: 'Session' })).toBeVisible({ timeout: 20_000 })
      await settled(page)
      await expect(box(page)).toHaveValue('half a thought')
      await expectSameFacts(page, id)
    } finally {
      await context.close()
    }
  })
})

test.describe('without passkeys: the sign-in survives a restart', () => {
  test.describe.configure({ mode: 'default' })
  let gw: OwnGateway
  let context: BrowserContext
  let page: Page
  test.beforeAll(async ({ browser }) => {
    gw = await ownGateway(await freePort(), { access: 'none', ollama: ollama.url })
    await gw.start()
    ;({ context, page } = await signedIn(browser, gw))
  })
  test.afterAll(async () => {
    await context?.close()
    await gw?.dispose()
  })
  test.beforeEach(async () => {
    if (!gw.running()) await gw.start()
  })

  test('a restart with the page open: the page reconnects, catches up and keeps the draft', async () => {
    const id = await sessionWithReply(page, `Restart reconnect ${stamp()}`)
    await openSession(page, id)
    await box(page).fill('half a thought')
    const status = page.locator('.topbar .health')
    await gw.stop()
    await expect(status).toHaveText('Reconnecting')
    await gw.start()
    // Written after the restart, before the page is back: the page must catch up on it.
    expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'After the restart' } })).ok()).toBe(true)
    await turnEnded(page, id)
    await expect(status).not.toHaveText(/^(Reconnecting|Connecting)/, { timeout: 60_000 })
    await expect(page.locator('section.transcript article')).toHaveCount(4)
    await expect(page.locator('section.transcript article').last()).toContainText(/Received: (\[web\] )?After the restart/)
    await expect(box(page)).toHaveValue('half a thought')
    await expectSameFacts(page, id, { views: ['second-tab'] })
  })

  /** Sends `slow:` from the page, kills the gateway while the reply is written, and starts it again. */
  async function killedMidTurn(title: string): Promise<string> {
    const id = await sessionWithReply(page, title)
    await openSession(page, id)
    await box(page).fill('slow: write a long report')
    await page.getByRole('button', { name: 'Send', exact: true }).click()
    await expect(page.locator('.page-head .pill')).toHaveText('Working')
    await expect(page.locator('section.transcript [aria-busy="true"]')).toHaveCount(1)
    await gw.kill()
    await gw.start()
    await expect(page.locator('.topbar .health')).not.toHaveText(/^(Reconnecting|Connecting)/, { timeout: 60_000 })
    // The gateway knows of no running turn after the crash.
    await turnEnded(page, id)
    return id
  }

  test('the gateway is killed mid-turn and started again: nothing stays Working or "being written"', async () => {
    const id = await killedMidTurn(`Killed mid-turn ${stamp()}`)
    const head = page.locator('.page-head')
    // The cut-off turn is recorded as a failure (see the next test): the only pill left says so.
    await expect(head.locator('.pill')).toHaveText('Failed', { timeout: 20_000 })
    await expect(head.getByRole('button', { name: /Stop/ })).toHaveCount(0)
    await expect(page.locator('.statusbar')).not.toContainText('Working since')
    await expect(page.locator('section.transcript [aria-busy="true"]')).toHaveCount(0)
    await expect(page.locator('.composer')).not.toContainText('A turn is running.')
    await expectSameFacts(page, id, {
      expected: (f) => {
        expect(f.pill).toBe('Failed')
        expect(f.list).toEqual({ group: 'Active tabs', icon: 'Failed' })
        expect(f.transcript.rows.filter((r) => r.writing)).toEqual([])
        expect(f.transcript.rows[2]?.text).toBe('slow: write a long report')
      },
    })
  })

  test('the gateway is killed mid-turn and started again: the turn says it did not finish', async () => {
    // The text streamed before the crash was never stored, so it is gone; the turn ends with a failure row instead.
    const id = await killedMidTurn(`Killed outcome ${stamp()}`)
    await expectSameFacts(page, id, {
      expected: (f) => {
        const rows = f.transcript.rows.slice(2)
        expect(rows[0]?.text).toBe('slow: write a long report')
        expect(rows.at(-1)?.text, 'the turn ends with a row saying it did not finish').toMatch(/interrupt|stopped|failed|did not finish|restart/i)
      },
    })
  })

  test('a restart while a question waits: the next message gets a normal reply from an OpenAI-compatible provider', async () => {
    // Such providers refuse a conversation with a tool call that has no result, as the
    // stand-in does; the question cut off by the restart must not break the session.
    const name = `openai-${stamp()}`
    expect((await page.request.post('/api/providers', {
      data: { name, type: 'openai-compatible', base_url: openai.url, api_key: GOOD_KEY, default_model: 'mock-gpt' },
    })).status()).toBe(201)
    const created = await (await page.request.post('/api/sessions/new', { data: { provider: name, model: 'mock-gpt' } })).json()
    const id = created.session_id as string
    expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'ask: Proceed? | Yes | No' } })).ok()).toBe(true)
    await expect.poll(async () => JSON.stringify(await (await page.request.get(`/api/sessions/${id}/questions`)).json()), { timeout: 30_000 })
      .toContain('Proceed?')
    await gw.kill()
    await gw.start()
    await turnEnded(page, id)
    expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'hello after the restart' } })).ok()).toBe(true)
    await turnEnded(page, id)
    await openSession(page, id)
    await expect(page.locator('section.transcript article').last()).toContainText(/Received: (\[web\] )?hello after the restart/, { timeout: 20_000 })
    await expect(page.locator('section.transcript article').last()).not.toContainText('Turn failed')
  })

  test('a reconnect after more than 50 missed entries across a restart shows exactly what a fresh page shows', async () => {
    const id = await sessionWithReply(page, `Gap 0 ${stamp()}`)
    let refuse = false
    await page.routeWebSocket(() => true, (ws) => {
      if (refuse) { void ws.close(); return }
      ws.connectToServer()
    })
    try {
      await openSession(page, id)
      await expect(page.locator('section.transcript article')).toHaveCount(2)
      const status = page.locator('.topbar .health')
      // The gateway restarts while the page cannot hear it, then writes more
      // than the stream replays (the newest 50 entries). A /stop with nothing
      // running writes one notice without a model call.
      refuse = true
      await gw.stop()
      await expect(status).toHaveText('Reconnecting')
      await gw.start()
      expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'Gap 1' } })).ok()).toBe(true)
      await turnEnded(page, id)
      for (let i = 0; i < 55; i++) {
        expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: '/stop' } })).ok()).toBe(true)
      }
      const total = ((await (await page.request.get(`/api/sessions/${id}/transcript`)).json()) as unknown[]).length
      expect(total).toBeGreaterThan(55)
      refuse = false
      // The page may reconnect by itself first; then the button is gone and the click is not needed.
      await page.getByRole('button', { name: 'Reconnect now' }).click({ timeout: 2_000 }).catch(() => {})
      await expect(status).not.toHaveText(/^(Reconnecting|Connecting)/, { timeout: 60_000 })
      await expect(page.locator('.topline')).toHaveCount(0, { timeout: 20_000 })
      const fresh = await context.newPage()
      try {
        await openSession(fresh, id)
        let shown: string[] | null = null
        await expect.poll(async () => (shown = await allRows(fresh)), { message: 'a fresh page reads every row' }).not.toBeNull()
        expect(shown!.length, 'a fresh page shows every entry').toBe(total)
        await expect.poll(() => allRows(page), { message: 'the page that reconnected shows what a fresh page shows', timeout: 20_000 }).toEqual(shown)
      } finally {
        await fresh.close()
      }
    } finally {
      await page.unrouteAll({ behavior: 'ignoreErrors' })
    }
  })
})
