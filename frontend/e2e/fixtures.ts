import { join } from 'node:path'
import { expect, test as base, type Browser, type Page } from '@playwright/test'
import { startGateway, type Gateway } from './gateway'
import { addVirtualPasskey, enrollmentToken } from './passkey'

/**
 * Every spec imports `test` and `expect` from here. Each Playwright worker
 * gets its own gateway (see gateway.ts) on port SEAL_E2E_PORT + 1 + 2 x its
 * slot (stride 2, so the static site preview's default port+1 is free),
 * set up once through the real first-run flow: a passkey, a vault and
 * the scripted Ollama as the provider. Its tests start signed in, from the
 * state that setup saved. A spec that tests setup itself asks for a fresh
 * gateway with `test.use({ setUpGateway: false })` and gets a worker of its own.
 */

type WorkerFixtures = {
  /** Whether the worker's gateway is set up before its tests run. */
  setUpGateway: boolean
  /** Whether the worker gateway offers the file explorer (the site preview's gate). */
  fileExplorerEnabled: boolean
  gateway: Gateway & { authFile: string | undefined }
}

const BASE_PORT = Number(process.env.SEAL_E2E_PORT ?? 18080)

export const test = base.extend<{ forgetChoices: void }, WorkerFixtures>({
  // The new-session page brings back the model and repository last started with; each test starts without them.
  forgetChoices: [async ({ gateway, request }, use) => {
    if (gateway.authFile) await request.put('/api/ui/state', { data: { kind: 'provider' } })
    await use()
  }, { auto: true }],

  setUpGateway: [true, { scope: 'worker', option: true }],
  fileExplorerEnabled: [true, { scope: 'worker', option: true }],

  gateway: [async ({ browser, setUpGateway, fileExplorerEnabled }, use, workerInfo) => {
    const gateway = await startGateway({
      port: BASE_PORT + 1 + workerInfo.parallelIndex * 2,
      staticDir: join(workerInfo.project.testDir, '..', 'dist'),
      log: join(workerInfo.project.outputDir, `gateway-${workerInfo.workerIndex}.log`),
      fileExplorerEnabled,
    })
    // For the helpers that read them (passkey.ts, the OpenAI mock's address).
    process.env.SEAL_E2E_HOME = gateway.home
    process.env.SEAL_E2E_OPENAI_URL = gateway.openaiUrl
    try {
      const authFile = setUpGateway ? await setUp(browser, gateway) : undefined
      await use({ ...gateway, authFile })
    } finally {
      await gateway.stop()
    }
  }, { scope: 'worker', timeout: 180_000 }],

  baseURL: async ({ gateway }, use) => use(gateway.url),
  storageState: async ({ gateway }, use) => use(gateway.authFile),
})

export { expect }

const escape = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')

/** Choose a model on the new-session page: the provider from its list, then the model by typing its name and picking it. */
export async function chooseModel(page: Page, provider: string, model: string): Promise<void> {
  await page.getByRole('combobox', { name: 'Provider' }).selectOption(provider)
  const box = page.getByRole('combobox', { name: 'Model' })
  await box.click()
  await box.fill(model)
  await page.getByRole('listbox', { name: 'Models' }).getByRole('option', { name: new RegExp(`^${escape(model)}( default)?$`) }).click()
}

/**
 * First-run setup through the app, as a person does it (01-setup.spec.ts
 * checks each step; this only gets through them), then the signed-in state
 * saved for the worker's tests.
 */
async function setUp(browser: Browser, gateway: Gateway): Promise<string> {
  const context = await browser.newContext({ baseURL: gateway.url })
  try {
    const page = await context.newPage()
    await addVirtualPasskey(page)
    await page.goto(`/#enroll=${await enrollmentToken()}`)
    await page.getByRole('button', { name: 'Register a passkey' }).click({ timeout: 20_000 })
    await page.getByRole('button', { name: 'Create vault' }).click({ timeout: 20_000 })
    await page.getByRole('radio', { name: /^ollama \(local\)/i }).check({ timeout: 30_000 })
    // Choosing a provider and connecting it are one page now.
    await page.getByRole('button', { name: 'Use Ollama (local) and test' }).click()
    await expect(page.getByText('Connected to Ollama (local)')).toBeVisible({ timeout: 20_000 })
    await page.getByRole('button', { name: 'Continue', exact: true }).click()
    // Two optional steps follow the provider: the machine step, then the
    // repository step. Leaving both reaches the completion page.
    await expect(page.getByRole('heading', { level: 1, name: 'Add a machine' })).toBeVisible({ timeout: 20_000 })
    await page.getByRole('button', { name: 'Not now' }).click({ timeout: 20_000 })
    await expect(page.getByRole('heading', { level: 1, name: 'Add a repository' })).toBeVisible({ timeout: 20_000 })
    await page.getByRole('button', { name: 'Not now' }).click({ timeout: 20_000 })
    await page.getByRole('button', { name: 'Open Seal without sending' }).click({ timeout: 20_000 })
    await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })
    const authFile = join(gateway.home, 'auth.json')
    await context.storageState({ path: authFile })
    return authFile
  } finally {
    await context.close()
  }
}

/**
 * How much of the transcript to show: the numbered positions in the session's head.
 *
 * The app opens at position 1, where a turn reads as your message, one line for the
 * work it took, and the turn's reply — so a spec that asserts fully-expanded shapes
 * sets the last position first. Every spec that folds differently per position calls
 * this rather than reaching into storage, so a change to how the setting is kept does
 * not touch the specs.
 */
export async function chooseDetail(page: Page, position: number): Promise<void> {
  const control = page.getByRole('group', { name: 'Detail, less to more' })
  await expect(control).toBeVisible({ timeout: 15_000 })
  await control.getByRole('button', { name: `${position} of 3` }).click()
  await expect(control.getByRole('button', { name: `${position} of 3` })).toHaveAttribute('aria-pressed', 'true')
}

/** Which position is in force, as the control reports it. */
export async function detailPosition(page: Page): Promise<number> {
  const group = page.getByRole('group', { name: 'Detail, less to more' })
  for (const n of [1, 2, 3]) {
    if ((await group.getByRole('button', { name: `${n} of 3` }).getAttribute('aria-pressed')) === 'true') return n
  }
  throw new Error('no position is pressed')
}
