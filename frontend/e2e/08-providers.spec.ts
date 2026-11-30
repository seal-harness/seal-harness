import { test, expect, type Locator, type Page } from '@playwright/test'
import { authState } from './passkey'
import { closedAddress, GOOD_KEY, RAW_ERROR_MARKER, type SeenRequest } from './fake-openai'

/**
 * OpenAI-compatible providers in the new app, against the scripted server in
 * `fake-openai.ts` (started by global-setup; its address is in
 * SEAL_E2E_OPENAI_URL). The key picks how the server behaves; the table is at
 * the top of that file.
 */

test.use({ storageState: async ({}, use) => use(authState()) })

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

/** Fill in Add provider for an OpenAI-compatible server and create it. */
async function addThroughForm(page: Page, name: string, key: string, address = OPENAI()): Promise<void> {
  await page.goto('/settings/providers?ui=new')
  await settings(page).getByRole('button', { name: 'Add provider' }).click()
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
  await expect(outcome).toContainText('The saved key works · 2 models')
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

test.fixme('a refused key: the advice fits the web page, not terminal commands', async ({ page }) => {
  // The page tells the person to run "/provider remove and /provider add", which only exist in the terminal.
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

test.fixme('a rate limited key: the advice fits the web page, not terminal commands', async ({ page }) => {
  // The page says "switch models with /model use", a terminal command the web page has no place for.
  await addThroughForm(page, unique('mock-limit'), 'rate-limited')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /rate limiting/)
  await expect(outcome).not.toContainText('/model')
})

test('a slow server: the test shows progress, then the outcome', async ({ page }) => {
  await addThroughForm(page, unique('mock-slow'), 'slow-key')
  const outcome = await testConnection(page)
  await expect(outcome).toContainText('Testing the saved key…')
  await expect(settings(page).getByRole('button', { name: 'Test connection' })).toBeDisabled()
  await expect(outcome).toContainText('Connected', { timeout: 20_000 })
  await expect(settings(page).getByRole('button', { name: 'Test connection' })).toBeEnabled()
})

test('a server error: the test fails and nothing claims success', async ({ page }) => {
  await addThroughForm(page, unique('mock-500'), 'server-error')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /HTTP 500/)
})

test.fixme('a server error: the server\'s own error text is not pasted into the page', async ({ page }) => {
  // The page shows the first 300 characters of the server's body (here a stack trace) after "HTTP 500:".
  await addThroughForm(page, unique('mock-500'), 'server-error')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /HTTP 500/)
  await expect(outcome).not.toContainText(RAW_ERROR_MARKER)
  await expect(outcome).not.toContainText('Traceback')
})

test('an unusable answer: the test fails and nothing claims success', async ({ page }) => {
  await addThroughForm(page, unique('mock-junk'), 'damaged')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /model list/)
})

test.fixme('an unusable answer: the page says so in plain words, without the server\'s body or a parser message', async ({ page }) => {
  // The page shows the JSON parser's message with the start of the body: 'Unexpected "<html><body>…", expecting JSON value'.
  await addThroughForm(page, unique('mock-junk'), 'damaged')
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /model list/)
  await expect(outcome).not.toContainText('<html>')
  await expect(outcome).not.toContainText('expecting JSON')
})

test('an address nothing answers on: the test says it could not connect', async ({ page }) => {
  await addThroughForm(page, unique('mock-gone'), GOOD_KEY, await closedAddress())
  const outcome = await testConnection(page)
  await expectRefused(page, outcome, /connection or transport error/)
})

test.fixme('a provider added with a default model can be chosen on the start page', async ({ page }) => {
  // The start page offers only a provider's listed models, and Add provider has no field for that list, so the new provider is not offered.
  const name = unique('mock-pick')
  await addThroughForm(page, name, GOOD_KEY)
  await page.goto('/?ui=new')
  await expect(page.getByRole('combobox', { name: 'Model' }).locator(`option[value="${name}/${MODEL}"]`)).toHaveCount(1)
})
