/**
 * Every scene the visual check draws: the app at one reference's size, from
 * fixed example data. scenes.visual.ts runs them; the report and the approve
 * command use the names.
 */
import { expect } from '@playwright/test'
import type { Page } from '@playwright/test'
import {
  AGENTS, appApi, cacheSession, connectAnswers, failedSession, forkDraft, NIGHTLY_WITH_NEXT, NO_SESSIONS, quietStream,
  SCHEDULES, SIGN_IN_NEEDED, SKILLS, PROVIDERS, vaultFails,
} from './fixtures.ts'
import type { Scene } from './scene.ts'

const schedulesApi = {
  ...appApi(), 'GET /api/cron': SCHEDULES, 'GET /api/cron/n1': NIGHTLY_WITH_NEXT, 'GET /api/agents': AGENTS, 'GET /api/providers/all': PROVIDERS,
}

const heading = (name: string) => async (page: import('@playwright/test').Page) =>
  expect(page.getByRole('heading', { name }).first()).toBeVisible()

export const scenes: Scene[] = [
  {
    name: 'WorkSession.light',
    path: '/sessions/s-cache',
    ...cacheSession,
    ready: async (page) => {
      await expect(page.getByRole('heading', { level: 1 })).toHaveText('Cache provider model list')
      await expect(page.getByText('Do you want me to update the pull request description')).toBeVisible()
      await expect(page.getByText('Tests first, as promised')).toBeVisible()
    },
  },
  {
    name: 'WorkSessionFailed.light',
    path: '/sessions/s-nightly',
    ...failedSession,
    ready: async (page) => {
      await expect(page.getByRole('heading', { level: 1 })).toHaveText('Nightly dependency check')
      await expect(page.getByRole('article', { name: 'Turn failed' }).getByRole('button', { name: 'Send again' })).toBeVisible()
    },
  },
  {
    name: 'WorkFork.light',
    path: '/sessions/s-cache/fork/2',
    ...forkDraft,
    api: { ...forkDraft.api, 'GET /api/providers': PROVIDERS, 'GET /api/providers/all': PROVIDERS },
    ready: async (page) => {
      await expect(page.getByRole('heading', { level: 1 })).toHaveText('Fork of Cache provider model list')
      await expect(page.getByText('Tests first, as promised')).toBeVisible()
    },
  },
  {
    name: 'WorkFirstSession.light',
    path: '/',
    api: {
      ...appApi(NO_SESSIONS), 'GET /api/agents': AGENTS, 'GET /api/providers': PROVIDERS, 'GET /api/providers/all': PROVIDERS,
      'GET /api/repos': [], 'GET /api/ui/state': { last_options: null, custom_models: [], repo_history: [] },
      // One machine, so there is nothing to choose and no machine picker.
      'GET /api/machines': { machines: [{ name: 'local', host: null, user: null, port: null, workspace: null, is_default: false, is_local: true, selectable: true, reason: null, summary: 'this machine' }], default: null },
    },
    stream: quietStream,
    ready: async (page) => {
      await expect(page.getByText('No sessions yet.')).toBeVisible()
      await expect(page.getByRole('heading', { name: 'What should the agent do?' })).toBeVisible()
    },
  },
  {
    name: 'SetSkills.light',
    path: '/settings/skills',
    api: { ...appApi(), 'GET /api/skills': SKILLS },
    stream: quietStream,
    ready: async (page) => { await expect(page.getByRole('textbox').filter({ hasText: '# Commit message' })).toBeVisible() },
  },
  {
    name: 'AutoSchedules.light',
    path: '/automation/schedules',
    api: schedulesApi,
    stream: quietStream,
    ready: async (page) => {
      await expect(page.getByText('Check the dependencies of seal-harness')).toBeVisible()
      await expect(page.getByText(/^Tomorrow \d\d:\d\d$/)).toBeVisible()
    },
  },
  {
    name: 'AutoScheduleHelper.light',
    path: '/automation/schedules',
    api: schedulesApi,
    stream: quietStream,
    act: async (page) => {
      await expect(page.getByText('Check the dependencies of seal-harness')).toBeVisible()
      await page.getByRole('button', { name: 'Help me set it up' }).click()
    },
    ready: async (page) => { await expect(page.getByRole('dialog')).toContainText('Runs every day at 03:00') },
  },
  {
    name: 'OnbSignIn.light',
    path: '/',
    api: { 'GET /api/auth/status': SIGN_IN_NEEDED },
    stream: {},
    ready: heading('Sign in to Seal Harness'),
  },
]

// Setup failures: each is caused by the gateway's answer to the person's own click.
const createVault = async (page: Page) => { await page.getByRole('button', { name: 'Create vault' }).click() }
const KEY = 'example-key-not-real'
const saveKey = async (page: Page) => {
  // Choosing a provider and connecting it are one page: pick the row, then save.
  await page.getByRole('radio', { name: /Ollama Cloud/ }).check()
  // Exact: each provider row is a label wrapping its radio, and three of their
  // descriptions say "Needs an API key", so a substring match is five elements.
  await page.getByLabel('API key', { exact: true }).fill(KEY)
  await page.getByRole('button', { name: 'Save and test' }).click()
}
const failed = (title: string) => async (page: Page) => expect(page.getByText(title, { exact: true })).toBeVisible()
const testFails = (cause: string) => ({ ok: false, cause, models: null })
scenes.push(
  {
    name: 'Onb2VaultNeedsAge.light',
    path: '/',
    api: vaultFails({ status: 422, body: { error: 'a required key-generation tool is not installed', code: 'age_missing', hint: 'install age-keygen or age-plugin-yubikey, then retry' } }),
    stream: {},
    act: createVault,
    ready: failed('The encryption tool is not installed on this machine'),
  },
  {
    name: 'Onb2VaultCannotOpen.light',
    path: '/',
    api: vaultFails({ status: 422, body: { error: 'the vault file cannot be opened with the recorded key', code: 'vault_unreadable' } }, true),
    stream: {},
    act: async (page) => { await page.getByRole('button', { name: 'Reopen the vault' }).click() },
    ready: failed('The key on this machine does not open the existing vault'),
  },
  {
    name: 'Onb2VaultYubiKey.light',
    path: '/',
    api: vaultFails({ status: 422, body: { error: 'the new key failed its encrypt/decrypt round-trip; nothing was written', code: 'key_no_answer' } }),
    stream: {},
    act: async (page) => {
      await page.getByRole('radio', { name: /YubiKey/ }).check()
      await createVault(page)
    },
    ready: failed('No YubiKey answered'),
  },
  {
    name: 'Onb4KeyRejected.light',
    path: '/',
    api: connectAnswers({ status: 200, body: {} }, testFails('provider-key-rejected')),
    stream: {},
    act: saveKey,
    ready: failed('Ollama Cloud rejected this key'),
  },
  {
    name: 'Onb4Unreachable.light',
    path: '/',
    api: connectAnswers({ status: 200, body: {} }, testFails('provider-timeout')),
    stream: {},
    act: saveKey,
    ready: failed('Could not reach Ollama Cloud'),
  },
  {
    name: 'Onb4RateLimited.light',
    path: '/',
    api: connectAnswers({ status: 200, body: {} }, testFails('provider-rate-limited')),
    stream: {},
    act: saveKey,
    ready: failed('The key is saved but untested'),
  },
  {
    name: 'Onb4VaultLocked.light',
    path: '/',
    api: connectAnswers({ status: 500, body: { error: 'vault not configured — run /vault setup', code: 'vault_not_open', state: 'locked' } }, null),
    stream: {},
    act: saveKey,
    ready: failed('The vault is locked, so the key was not saved'),
  },
  {
    name: 'Onb4Connected.light',
    path: '/',
    api: connectAnswers({ status: 200, body: {} }, { ok: true, cause: null, models: 38, verified: true, latencyMs: 212 }),
    stream: {},
    act: saveKey,
    ready: failed('Connected to Ollama Cloud'),
  },
  {
    name: 'Onb4ConnectedDetails.light',
    path: '/',
    api: connectAnswers({ status: 200, body: {} }, { ok: true, cause: null, models: 38, verified: true, latencyMs: 212 }),
    stream: {},
    act: async (page) => {
      await saveKey(page)
      await page.getByRole('button', { name: /Technical details/ }).click()
    },
    ready: failed('Response time: 212 ms'),
  },
  {
    name: 'OnbDoneCheckFailed.light',
    path: '/',
    // The repository step follows Connect, and reading its list is a request
    // of its own; the completion page shows what it read.
    api: { ...connectAnswers({ status: 200, body: {} }, testFails('provider-unreachable')), 'GET /api/repos': [] },
    stream: {},
    act: async (page) => {
      await saveKey(page)
      await page.getByRole('button', { name: /^Continue anyway/ }).click()
      // The provider is not reachable, but the wizard still ends with two
      // optional steps (repository, then machine): Not now on each is how a
      // first run without either goes on.
      await page.getByRole('button', { name: 'Not now' }).click()
      await expect(page.getByRole('heading', { level: 1, name: 'Add a machine' })).toBeVisible({ timeout: 20_000 })
      await page.getByRole('button', { name: 'Not now' }).click()
    },
    ready: heading('Seal Harness is almost ready'),
  },
  {
    name: 'Onb5Machines.light',
    path: '/',
    api: { ...connectAnswers({ status: 200, body: {} }, { ok: true, cause: null, models: 38, verified: true, latencyMs: 212 }), 'GET /api/repos': [] },
    stream: {},
    act: async (page) => {
      await saveKey(page)
      // The repository step's Continue leads to the optional machine step.
      await page.getByRole('button', { name: 'Not now' }).click()
      await expect(page.getByRole('heading', { level: 1, name: 'Add a machine' })).toBeVisible({ timeout: 20_000 })
    },
    ready: heading('Add a machine'),
  },
)

// The narrow layouts: under 1,100 px the session list opens from the top bar; under 800 px list and editor are two steps.
const agentsApi = {
  ...appApi(), 'GET /api/agents': AGENTS, 'GET /api/providers': PROVIDERS, 'GET /api/providers/all': PROVIDERS,
  'GET /api/tools': [{ name: 'FILE_READ' }, { name: 'SHELL_EXEC' }],
}
scenes.push(
  { ...scenes[0]!, name: 'WorkNarrow.light' },
  {
    ...scenes[0]!,
    name: 'WorkNarrowList.light',
    act: async (page) => { await page.getByRole('button', { name: 'Session list', exact: true }).click() },
    ready: async (page) => { await expect(page.getByRole('dialog', { name: 'Session list' }).getByText('Cache provider model list')).toBeVisible() },
  },
  {
    name: 'SetNarrowList.light',
    path: '/settings/agents',
    api: agentsApi,
    stream: quietStream,
    ready: async (page) => { await expect(page.getByRole('region', { name: 'Agents' }).getByRole('button', { name: /seal-coder/ })).toBeVisible() },
  },
  {
    name: 'SetNarrowEditor.light',
    path: '/settings/agents',
    api: agentsApi,
    stream: quietStream,
    act: async (page) => { await page.getByRole('region', { name: 'Agents' }).getByRole('button', { name: /seal-coder/ }).click() },
    ready: heading('seal-coder'),
  },
)

// The dark theme: the same scenes with the system set to dark, against the derived dark references.
for (const name of ['WorkSession', 'WorkFirstSession', 'SetSkills', 'AutoSchedules', 'OnbSignIn', 'WorkNarrow', 'SetNarrowList', 'SetNarrowEditor']) {
  const light = scenes.find((s) => s.name === `${name}.light`)
  if (light) scenes.push({ ...light, name: `${name}.dark` })
}

export const sceneNames = (): string[] => scenes.map((s) => s.name)
