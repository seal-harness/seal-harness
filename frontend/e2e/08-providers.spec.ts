import type { Locator, Page } from '@playwright/test'
import { chooseDetail, chooseModel, test, expect } from './fixtures'
import { closedAddress, GOOD_KEY, RAW_ERROR_MARKER, STREAM_OPTIONS_KEY, type SeenRequest } from './fake-openai'

/**
 * OpenAI-compatible providers in the new app, against the scripted server in
 * `fake-openai.ts` (one per worker, started with its gateway; its address is in
 * SEAL_E2E_OPENAI_URL). The key picks how the server behaves, and so does a
 * marker at the start of a message; the table is at the top of that file.
 */

const OPENAI = (): string => {
  const url = process.env.SEAL_E2E_OPENAI_URL
  if (!url) throw new Error('SEAL_E2E_OPENAI_URL is not set; run through playwright test')
  return url
}

const MODEL = 'mock-gpt'
const settings = (page: Page) => page.getByRole('main', { name: 'Settings' })
const unique = (prefix: string) => `${prefix}-${Date.now().toString(36)}${Math.floor(Math.random() * 1000)}`

/** What the scripted server was asked since `from` (an index into its log). */
async function seenSince(page: Page, from = 0): Promise<SeenRequest[]> {
  const res = await page.request.get(`${OPENAI().replace(/\/v1$/, '')}/_mock/requests`)
  return ((await res.json()) as SeenRequest[]).slice(from)
}

/** Fill in New provider for an OpenAI-compatible server and create it. */
async function addThroughForm(page: Page, name: string, key: string, address = OPENAI()): Promise<void> {
  await page.goto('/settings/providers?ui=new')
  await settings(page).getByRole('button', { name: 'New provider', exact: true }).click()
  await page.getByLabel('Provider', { exact: true }).selectOption('openai-compatible')
  await page.getByLabel('Name', { exact: true }).fill(name)
  await page.getByLabel('Address', { exact: true }).fill(address)
  await page.getByLabel('API key', { exact: true }).fill(key)
  await page.getByLabel('Default model', { exact: true }).fill(MODEL)
  await page.getByRole('button', { name: 'Create provider' }).click()
  await expect(settings(page).getByRole('heading', { name, exact: true })).toBeVisible()
}

/** Press Test connection and return the line where the outcome is shown. */
async function testConnection(page: Page): Promise<Locator> {
  await settings(page).getByRole('button', { name: 'Test connection' }).click()
  return settings(page).locator('.editor-actions').getByRole('status')
}

/** The test failed, and nothing on the page claims it worked. */
async function expectRefused(page: Page, outcome: Locator, why: RegExp): Promise<void> {
  await expect(outcome).toContainText('Test failed', { timeout: 20_000 })
  await expect(outcome).toContainText(why)
  await expect(outcome).not.toContainText('Connected')
  await expect(settings(page).getByText('The saved key works')).toHaveCount(0)
}

// ── Settings → Providers ────────────────────────────────────────────────

test('a good key: the provider is listed and Test connection reads its models', async ({ page }) => {
  const name = unique('mock-ok')
  const before = (await seenSince(page)).length
  await addThroughForm(page, name, GOOD_KEY)
  const row = settings(page).getByRole('region', { name: 'Providers' }).getByRole('button', { name: new RegExp(name) })
  await expect(row).toContainText(MODEL)
  await expect(row).toContainText('Key saved')
  const outcome = await testConnection(page)
  await expect(outcome).toContainText('Connected')
  await expect(outcome).toContainText('2 models')
  const asked = await seenSince(page, before)
  expect(asked).toContainEqual(expect.objectContaining({ method: 'GET', path: '/v1/models', key: GOOD_KEY }))
  await page.reload()
  await expect(row).toBeVisible()
})

test('a refused key: the test says the key was refused and nothing claims success', async ({ page }) => {
  await addThroughForm(page, unique('mock-bad'), 'bad-key')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /rejected the API key/)
  await expect(outcome).not.toContainText(RAW_ERROR_MARKER)
})

test('a refused key: the advice fits the web page, not terminal commands', async ({ page }) => {
  await addThroughForm(page, unique('mock-bad'), 'bad-key')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /rejected the API key/)
  await expect(outcome).not.toContainText('/provider')
})

test('a rate limited key: the test says so and nothing claims success', async ({ page }) => {
  await addThroughForm(page, unique('mock-limit'), 'rate-limited')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /rate limiting/)
  await expect(outcome).not.toContainText(RAW_ERROR_MARKER)
})

test('a rate limited key: the advice fits the web page, not terminal commands', async ({ page }) => {
  await addThroughForm(page, unique('mock-limit'), 'rate-limited')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /rate limiting/)
  await expect(outcome).not.toContainText('/model')
})

test('a slow server: the test shows progress, then the outcome', async ({ page }) => {
  await addThroughForm(page, unique('mock-slow'), 'slow-key')
  const outcome = await testConnection(page)
  await expect(outcome).toContainText('Checking…')
  await expect(settings(page).getByRole('button', { name: 'Test connection' })).toBeDisabled()
  await expect(outcome).toContainText('Connected', { timeout: 20_000 })
  await expect(settings(page).getByRole('button', { name: 'Test connection' })).toBeEnabled()
})

test('a server error: the test fails and nothing claims success', async ({ page }) => {
  await addThroughForm(page, unique('mock-500'), 'server-error')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /The provider returned an error\./)
})

test('a server error: the server\'s own error text is not pasted into the page', async ({ page }) => {
  await addThroughForm(page, unique('mock-500'), 'server-error')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /The provider returned an error\./)
  await expect(outcome).not.toContainText(RAW_ERROR_MARKER)
  await expect(outcome).not.toContainText('Traceback')
})

test('an unusable answer: the test fails and nothing claims success', async ({ page }) => {
  await addThroughForm(page, unique('mock-junk'), 'damaged')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /The answer was unusable\./)
})

test('an unusable answer: the page says so in plain words, without the server\'s body or a parser message', async ({ page }) => {
  await addThroughForm(page, unique('mock-junk'), 'damaged')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /The answer was unusable\./)
  await expect(outcome).not.toContainText('<html>')
  await expect(outcome).not.toContainText('expecting JSON')
})

test('an address nothing answers on: the test says it could not connect', async ({ page }) => {
  await addThroughForm(page, unique('mock-gone'), GOOD_KEY, await closedAddress())
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /could not be reached/)
})

test('a failed test stays shown after a save that changes neither the key nor the address', async ({ page }) => {
  await addThroughForm(page, unique('mock-gone'), GOOD_KEY, await closedAddress())
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /could not be reached/)
  await page.getByLabel('Default model', { exact: true }).fill('mock-gpt-mini')
  await settings(page).getByRole('button', { name: 'Save changes' }).click()
  await expect(settings(page).locator('.editor .page-head')).not.toContainText('Unsaved')
  await expect(outcome).toContainText('Test failed')
  await expect(outcome).not.toContainText('Saved')
  await expect(settings(page).locator('.editor .page-head')).toContainText('Test failed')
})

test('Ollama saved at an address nothing answers on is not shown as Running', async ({ page }) => {
  await page.goto('/settings/providers?ui=new')
  const list = settings(page).getByRole('region', { name: 'Providers' })
  await list.getByRole('button', { name: /Ollama \(local\)/ }).click()
  const head = settings(page).locator('.editor .page-head')
  await expect(head).toContainText('Running')
  const address = page.getByLabel('Address', { exact: true })
  const before = await address.inputValue()
  try {
    await address.fill((await closedAddress()).replace(/\/v1$/, ''))
    await settings(page).getByRole('button', { name: 'Save changes' }).click()
    await expect(settings(page).locator('.editor-status')).toContainText('Saved')
    await expect(head).not.toContainText('Running')
    await expect(head).toContainText('Not running')
    await expect(list.getByRole('button', { name: /Ollama \(local\)/ })).not.toContainText('Running')
  } finally {
    await page.request.put('/api/providers/ollama', { data: { base_url: before } })
  }
})

test('a provider added with a default model can be chosen on the start page', async ({ page }) => {
  const name = unique('mock-pick')
  await addThroughForm(page, name, GOOD_KEY)
  await page.goto('/?ui=new')
  await page.getByRole('combobox', { name: 'Provider' }).selectOption(name)
  await expect(page.getByRole('combobox', { name: 'Model' })).toHaveValue(MODEL)
  await page.getByRole('combobox', { name: 'Model' }).focus()
  await expect(page.getByRole('listbox', { name: 'Models' }).getByRole('option', { name: `${MODEL} default`, exact: true })).toHaveCount(1)
})

// ── Sessions on an OpenAI-compatible provider ───────────────────────────

test.describe('sessions on an OpenAI-compatible provider', () => {
  /** Wait until the scripted server is asked for a completion. */
  async function turnReachedProvider(page: Page, before: number): Promise<void> {
    await expect.poll(async () => (await seenSince(page, before)).some((r) => r.method === 'POST' && r.path === '/v1/chat/completions'),
      { message: 'the gateway should ask the provider for a completion', timeout: 15_000 }).toBe(true)
  }

  /** A provider on the scripted server, made through the API. */
  async function provider(page: Page, key = GOOD_KEY): Promise<string> {
    const name = unique('chat')
    const made = await page.request.post('/api/providers', {
      data: { name, type: 'openai-compatible', base_url: OPENAI(), api_key: key, default_model: MODEL },
    })
    expect(made.status()).toBe(201)
    return name
  }

  /** Start a session from the start page on that provider's model; returns its id. */
  async function startSession(page: Page, providerName: string, text: string): Promise<string> {
    const before = (await seenSince(page)).length
    await page.goto('/?ui=new')
    await chooseModel(page, providerName, MODEL)
    await page.getByRole('textbox', { name: 'First message to the agent' }).fill(text)
    await page.getByRole('button', { name: 'Start session' }).click()
    await expect(page).toHaveURL(/\/sessions\/[^/?]+/)
    await turnReachedProvider(page, before)
    return decodeURIComponent(new URL(page.url()).pathname.split('/').pop() ?? '')
  }

  const messages = (page: Page) => page.getByRole('region', { name: 'Messages' }).getByRole('article')

  /** Wait until the gateway has stored something for the session. */
  async function gatewayRecorded(page: Page, path: string, needle: string, what: string): Promise<void> {
    await expect.poll(async () => {
      const res = await page.request.get(path, { timeout: 5_000 }).catch(() => null)
      return Boolean(res?.ok() && (await res.text()).includes(needle))
    }, { message: `the gateway should store ${what}`, timeout: 20_000 }).toBe(true)
  }

  /** Wait until Seal has recorded the turn's failure. */
  const failureRecorded = (page: Page, id: string) =>
    gatewayRecorded(page, `/api/sessions/${id}/transcript`, '"failure"', "the turn's failure")

  /** The failed turn's own row: a fixed sentence, never the provider's text. */
  async function expectFailedTurn(page: Page, sentence: string): Promise<void> {
    const failure = messages(page).filter({ hasText: 'Turn failed' })
    await expect(failure).toContainText(`Turn failed — ${sentence}`)
    await expect(page.getByRole('region', { name: 'Messages' })).not.toContainText(RAW_ERROR_MARKER)
    await expect(page.getByRole('region', { name: 'Messages' })).not.toContainText('Traceback')
  }

  /** Start a session whose turn fails, and wait until the failure is recorded and shown. */
  async function failedSession(page: Page, providerName: string, text: string): Promise<string> {
    const id = await startSession(page, providerName, text)
    await failureRecorded(page, id)
    await expect(messages(page).first()).toContainText(text)
    await expect(messages(page).filter({ hasText: 'Turn failed' })).toHaveCount(1)
    return id
  }

  test('a normal reply from the provider appears in the session', async ({ page }) => {
    const name = await provider(page)
    const before = (await seenSince(page)).length
    const text = `Summarise the open issues ${Date.now()}`
    const id = await startSession(page, name, text)
    await gatewayRecorded(page, `/api/sessions/${id}/transcript`, 'The OpenAI-compatible stand-in answered this turn.', 'the reply')
    const reply = messages(page).filter({ hasText: 'The OpenAI-compatible stand-in answered this turn.' })
    await expect(reply).toContainText(text, { timeout: 20_000 })
    await expect(reply.locator('strong', { hasText: 'Received:' })).toBeVisible()
    const asked = await seenSince(page, before)
    expect(asked).toContainEqual(expect.objectContaining({ method: 'POST', path: '/v1/chat/completions', key: GOOD_KEY, model: MODEL }))
  })

  test('a streamed reply grows on the page while it is written', async ({ page }) => {
    const name = await provider(page)
    const before = (await seenSince(page)).length
    await startSession(page, name, `stream: Explain the release process ${Date.now()}`)
    expect(await seenSince(page, before)).toContainEqual(expect.objectContaining({ path: '/v1/chat/completions', stream: true }))
    const reply = messages(page).filter({ hasText: 'More of the streamed answer follows.' })
    const lengths = new Set<number>()
    await expect.poll(async () => {
      const n = (await reply.count()) > 0 ? (await reply.first().innerText()).length : 0
      if (n > 0) lengths.add(n)
      return lengths.size
    }, { timeout: 20_000, intervals: [50] }).toBeGreaterThan(2)
  })

  test('a tool call from the provider asks the person, and the answer goes back', async ({ page }) => {
    const name = await provider(page)
    const before = (await seenSince(page)).length
    const id = await startSession(page, name, `ask: Which branch should I use? | main | develop ${Date.now()}`)
    // The call came streamed, in pieces (see fake-openai.ts).
    expect(await seenSince(page, before)).toContainEqual(expect.objectContaining({ path: '/v1/chat/completions', stream: true }))
    await gatewayRecorded(page, `/api/sessions/${id}/questions`, 'Which branch should I use?', 'the question')
    const card = page.getByRole('region', { name: 'Question' })
    await expect(card).toContainText('Which branch should I use?', { timeout: 20_000 })
    await expect(card.getByRole('button', { name: 'develop' })).toBeVisible()
    await card.getByRole('button', { name: 'main' }).click()
    await expect(card).toHaveCount(0)
    const reply = messages(page).filter({ hasText: 'Answer received:' })
    await expect(reply).toContainText('main')
  })

  // The gateway runs supervised: a tool that acts on the outside world waits for an approval.
  test.describe('approvals', () => {
    /** A session whose tool call waits for an approval; the card shows it. */
    async function awaitingApproval(page: Page, command: string): Promise<{ id: string; card: Locator }> {
      const name = await provider(page)
      const id = await startSession(page, name, `tool: ${command}`)
      await gatewayRecorded(page, `/api/sessions/${id}/questions`, 'SHELL_EXEC', 'the approval')
      const card = page.getByRole('region', { name: 'Approval' })
      await expect(card).toContainText('Run SHELL_EXEC?', { timeout: 20_000 })
      await expect(card.getByLabel('Input')).toContainText(command)
      return { id, card }
    }

    test('Allow once runs the tool, the turn goes on, and the decision stays in the transcript', async ({ page }) => {
      const { id, card } = await awaitingApproval(page, `echo approved-${Date.now()}`)
      const answers: string[] = []
      page.on('request', (r) => { if (r.url().endsWith('/answer')) answers.push(r.postData() ?? '') })
      await card.getByRole('button', { name: 'Allow once' }).click()
      await expect(card).toHaveCount(0)
      expect(answers.map((a) => JSON.parse(a))).toEqual([{ scope: 'once' }])
      await expect(messages(page).filter({ hasText: 'Tool result:' })).toBeVisible({ timeout: 20_000 })
      const decision = page.getByRole('article', { name: 'Approval: Allowed once' })
      await expect(decision).toContainText('SHELL_EXEC')
      await page.reload()
      await expect(decision).toContainText('SHELL_EXEC')
      expect(await (await page.request.get(`/api/sessions/${id}/questions`)).json()).toEqual([])
    })

    test('Reject tells the agent no, and nothing runs', async ({ page }) => {
      const { card } = await awaitingApproval(page, `echo rejected-${Date.now()}`)
      await card.getByRole('button', { name: 'Reject' }).click()
      await expect(card).toHaveCount(0)
      await expect(messages(page).filter({ hasText: 'Tool result:' })).toContainText('rejected by human', { timeout: 20_000 })
      await expect(page.getByRole('article', { name: 'Approval: Rejected' })).toContainText('SHELL_EXEC')
    })

    test('Allow for this session: the next call of that tool in the session runs without asking', async ({ page }) => {
      const { id, card } = await awaitingApproval(page, `echo session-${Date.now()}`)
      await card.getByRole('button', { name: 'Allow for this session' }).click()
      await expect(card).toHaveCount(0)
      await expect(messages(page).filter({ hasText: 'Tool result:' })).toHaveCount(1, { timeout: 20_000 })
      expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: `tool: echo again-${Date.now()}` } })).ok()).toBe(true)
      await expect(messages(page).filter({ hasText: 'Tool result:' })).toHaveCount(2, { timeout: 20_000 })
      await expect(page.getByRole('region', { name: 'Approval' })).toHaveCount(0)
      await expect(page.getByRole('article', { name: 'Approval: Allowed for this session' })).toHaveCount(2)
    })
  })

  test('a question asked before the page follows the session still shows', async ({ page }) => {
    // The page follows a session's live updates once its transcript has loaded. Hold that load
    // back past the moment the (slow) provider asks, so the question is neither in the list the
    // page read first nor sent to it as it was asked.
    const name = await provider(page, 'slow-key')
    await page.route(/\/api\/sessions\/[^/]+\/transcript/, async (route) => {
      // Let the load through only once the gateway lists the question.
      const questions = route.request().url().replace(/\/transcript.*$/, '/questions')
      await expect.poll(async () => JSON.stringify(await (await page.request.get(questions)).json()), { timeout: 15_000 })
        .toContain('Which tag should I use?')
      await route.continue()
    })
    try {
      await page.goto('/?ui=new')
      await chooseModel(page, name, MODEL)
      await page.getByRole('textbox', { name: 'First message to the agent' }).fill(`ask: Which tag should I use? | v1 | v2 ${Date.now()}`)
      await page.getByRole('button', { name: 'Start session' }).click()
      await expect(page.getByRole('region', { name: 'Question' })).toContainText('Which tag should I use?', { timeout: 15_000 })
    } finally {
      // The route above still polls the gateway while the page loads. Left
      // registered, that callback is still in flight when the test ends and
      // Playwright fails the test with "apiRequestContext.get: Test ended."
      // while running route callback. Unrouting first, ignoring errors from
      // a request that is already cancelled, lets it drain.
      await page.unrouteAll({ behavior: 'ignoreErrors' })
    }
  })

  test('a provider error fails the turn with a fixed sentence', async ({ page }) => {
    const name = await provider(page)
    await failedSession(page, name, `error: Tidy the changelog ${Date.now()}`)
    await expectFailedTurn(page, 'the provider returned an error')
  })

  test('a provider that refuses a request field: the session shows only the fixed sentence, never the provider\'s text', async ({ page }) => {
    const name = await provider(page, STREAM_OPTIONS_KEY)
    const id = await failedSession(page, name, `Draft the release notes ${Date.now()}`)
    await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
    await expectFailedTurn(page, 'the provider returned an error')
    await expect(page.getByRole('main', { name: 'Session' })).not.toContainText('stream_options')
    const transcript = await (await page.request.get(`/api/sessions/${id}/transcript`)).text()
    expect(transcript).not.toContain('stream_options')
    expect(transcript).not.toContain(STREAM_OPTIONS_KEY)
  })

  test('a refused key fails the turn with a fixed sentence', async ({ page }) => {
    const name = await provider(page, 'bad-key')
    await failedSession(page, name, `Check the build ${Date.now()}`)
    await expectFailedTurn(page, 'the provider refused the API key')
  })

  test('a rate limited key fails the turn with a fixed sentence', async ({ page }) => {
    const name = await provider(page, 'rate-limited')
    await failedSession(page, name, `Check the logs ${Date.now()}`)
    await expectFailedTurn(page, 'the provider refused the request: too many requests')
  })

  test('a reply that breaks off midway says so and keeps the text that came, live and after reloading', async ({ page }) => {
    const name = await provider(page)
    const text = `fail: Rename the module ${Date.now()}`
    await failedSession(page, name, text)
    await expectFailedTurn(page, 'the reply broke off')
    const failure = messages(page).filter({ hasText: 'Turn failed' })
    await expect(failure).not.toContainText('could not be reached')
    // The first half of the reply, as it was streamed, stays above the failure.
    const partial = messages(page).filter({ hasText: 'Received:' })
    await expect(partial).toHaveCount(1)
    await expect(partial).toContainText(text)
    await expect(page.getByRole('region', { name: 'Messages' })).not.toContainText('answered this turn')
    await page.reload()
    await expect(messages(page).filter({ hasText: 'Turn failed' })).toContainText('Turn failed — the reply broke off')
    await expect(messages(page).filter({ hasText: 'Received:' })).toContainText(text)
  })

  test('a turn that fails while the session is open marks the session failed', async ({ page }) => {
    const name = await provider(page)
    const id = await startSession(page, name, `error: Sort the backlog ${Date.now()}`)
    await failureRecorded(page, id)
    await expect(page.getByRole('main', { name: 'Session' }).getByText('Failed', { exact: true })).toBeVisible()
  })

  test('a turn that fails while the session is open shows the message and the failure without reloading', async ({ page }) => {
    const name = await provider(page)
    const text = `error: Sort the backlog ${Date.now()}`
    const id = await startSession(page, name, text)
    await failureRecorded(page, id)
    await expect(messages(page).first()).toContainText(text)
    await expectFailedTurn(page, 'the provider returned an error')
  })

  test('a session whose turn failed still says Failed after reloading', async ({ page }) => {
    const name = await provider(page)
    await failedSession(page, name, `error: Close stale issues ${Date.now()}`)
    await page.reload()
    await expect(messages(page).filter({ hasText: 'Turn failed' })).toHaveCount(1)
    await expect(page.getByRole('main', { name: 'Session' }).getByText('Failed', { exact: true })).toBeVisible()
  })

  test('a failed turn shows as failed in the session list', async ({ page }) => {
    const name = await provider(page)
    const title = `error: List failing jobs ${Date.now()}`
    await failedSession(page, name, title)
    const row = page.getByRole('navigation', { name: 'Sessions' }).getByRole('link', { name: new RegExp(title) })
    await expect(row.getByRole('img', { name: 'Failed' })).toBeVisible()
  })

  test('Continue sends "continue" as a new message, which starts a turn and is kept in the transcript', async ({ page }) => {
    const name = await provider(page)
    const text = `error: Tidy the changelog ${Date.now()}`
    const id = await failedSession(page, name, text)
    const card = page.getByRole('article', { name: 'Turn failed' })
    await expect(card.getByRole('button', { name: 'Continue' })).toHaveClass(/btn-primary/)
    await expect(card.getByRole('button', { name: 'Send again' })).not.toHaveClass(/btn-primary/)
    const box = page.getByRole('textbox', { name: /^Message to / })
    await box.fill('my own draft')
    const before = (await seenSince(page)).length

    await card.getByRole('button', { name: 'Continue' }).click()
    await expect(card.getByRole('status')).toHaveText('Sent "continue".')
    await turnReachedProvider(page, before)
    await expect(messages(page).filter({ hasText: 'Received:' })).toContainText('continue')
    await expect(box).toHaveValue('my own draft')
    await page.reload()
    await expect(page.getByRole('region', { name: 'Messages' }).getByText('continue', { exact: true })).toHaveCount(1)
    expect(await (await page.request.get(`/api/sessions/${id}/transcript`)).text()).toContain('"continue"')
  })

  test('Send again puts the failed message and its file back in the box, sends nothing, and asks before replacing a draft', async ({ page }) => {
    const name = await provider(page, 'bad-key')
    const text = `Summarise the notes ${Date.now()}`
    const before = (await seenSince(page)).length
    await page.goto('/?ui=new')
    await chooseModel(page, name, MODEL)
    await page.getByRole('textbox', { name: 'First message to the agent' }).fill(text)
    await page.locator('input[type=file][multiple]').setInputFiles({ name: 'notes.txt', mimeType: 'text/plain', buffer: Buffer.from('three notes') })
    await page.getByRole('button', { name: 'Start session' }).click()
    await expect(page).toHaveURL(/\/sessions\/[^/?]+/)
    await turnReachedProvider(page, before)
    const card = page.getByRole('article', { name: 'Turn failed' })
    await expect(card).toContainText('The agent stopped partway. Commands it had already run and files it had already changed stay as they are.')
    const asked = (await seenSince(page)).length
    await expect(messages(page).filter({ hasText: text })).toHaveCount(1)
    const shown = await messages(page).count()

    const box = page.getByRole('textbox', { name: /^Message to / })
    const files = page.getByRole('list', { name: 'Attached files' }).getByRole('listitem')
    await card.getByRole('button', { name: 'Send again' }).click()
    await expect(box).toHaveValue(text)
    await expect(box).toBeFocused()
    await expect(files).toHaveCount(1)
    await expect(files.first()).toContainText(/notes\.txt.*Ready/)
    await expect(card.getByRole('status')).toHaveText('Put back in the message box. Nothing was sent.')

    await box.fill('my own draft')
    await card.getByRole('button', { name: 'Send again' }).click()
    await expect(card).toContainText('The message box already has a draft. Replace it with this message?')
    await card.getByRole('button', { name: 'Keep draft' }).click()
    await expect(box).toHaveValue('my own draft')
    await card.getByRole('button', { name: 'Send again' }).click()
    await card.getByRole('button', { name: 'Replace draft' }).click()
    await expect(box).toHaveValue(text)
    await expect(files).toHaveCount(1)

    expect(await messages(page).count()).toBe(shown)
    expect((await seenSince(page, asked)).filter((r) => r.path === '/v1/chat/completions')).toEqual([])
  })
})
