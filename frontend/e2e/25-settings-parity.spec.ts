import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'

const settings = (page: Page) => page.getByRole('main', { name: 'Settings' })
const providers = (page: Page) => settings(page).getByRole('region', { name: 'Providers' })
const machines = (page: Page) => page.getByRole('main', { name: 'Machines' }).getByRole('region', { name: 'Machines' })

/** Records the method, path and body of each request under `prefix` that would change something. */
function sent(page: Page, prefix: string): string[] {
  const seen: string[] = []
  page.on('request', (r) => {
    const path = new URL(r.url()).pathname
    if (r.method() !== 'GET' && path.startsWith(prefix)) seen.push(`${r.method()} ${path} ${r.postData() ?? ''}`.trim())
  })
  return seen
}

test('providers: plain http to another machine is accepted, with a warning', async ({ page }) => {
  await page.goto('/settings/providers')
  await providers(page).getByRole('button', { name: 'New provider' }).click()
  await page.getByLabel('Provider', { exact: true }).selectOption('openai-compatible')
  await page.getByLabel('Name', { exact: true }).fill('e2e-lan')
  await page.getByLabel('Address').fill('http://192.168.1.50:8000/v1')
  await page.getByLabel('Default model').fill('qwen3')
  await expect(settings(page)).toContainText('cross the network unencrypted')
  await expect(settings(page).getByRole('button', { name: 'Create provider' })).toBeEnabled()
  await page.getByLabel('Address').fill('http://localhost:8000/v1')
  await expect(settings(page)).not.toContainText('cross the network unencrypted')
})

test('providers: the default cannot be unticked, only moved to another provider', async ({ page }) => {
  await page.goto('/settings/providers')
  await providers(page).getByRole('button', { name: /Ollama \(local\)/ }).click()
  const useIt = page.getByLabel('Use this provider for new sessions')
  await expect(useIt).toBeChecked()
  await expect(useIt).toBeDisabled()
  await expect(settings(page)).toContainText('tick this box on another provider')
})

test('providers: Ollama can be reset to its defaults', async ({ page }) => {
  const before = (await (await page.request.get('/api/providers/all')).json()) as { name: string; baseUrl: string | null; defaultModel: string | null; models: string[] | null }[]
  const ollama = before.find((p) => p.name === 'ollama')
  const address = ollama?.baseUrl ?? ''
  try {
    await page.goto('/settings/providers')
    await providers(page).getByRole('button', { name: /Ollama \(local\)/ }).click()
    await expect(page.getByLabel('Address')).toHaveValue(address)
    await settings(page).getByRole('button', { name: 'Reset to defaults' }).click()
    const dialog = page.getByRole('dialog')
    await expect(dialog).toContainText('forgets the address')
    await dialog.getByRole('button', { name: 'Reset to defaults' }).click()
    await expect(dialog).toHaveCount(0)
    await expect(page.getByLabel('Address')).not.toHaveValue(address)
    await expect(page.getByRole('heading', { name: 'Ollama (local)' })).toBeVisible()
  } finally {
    // The worker's gateway reaches the scripted Ollama at this address. The
    // reset also forgot the default model and the models Ollama listed,
    // which the specs after this one offer: put them back too.
    await page.request.put('/api/providers/ollama', { data: { base_url: address, default_model: ollama?.defaultModel, models: ollama?.models ?? [] } })
    await page.request.put('/api/providers/default', { data: { provider: 'ollama' } })
    expect((await page.request.post('/api/providers/ollama/test', { data: {} })).ok()).toBe(true)
  }
})

test('secrets: a value of only spaces is refused', async ({ page }) => {
  await page.goto('/settings/secrets')
  await settings(page).getByRole('region', { name: 'Secrets' }).getByRole('button', { name: /Add (a )?secret/ }).first().click()
  await page.getByLabel('Name', { exact: true }).fill('E2E_SPACES')
  await page.getByLabel('Value', { exact: true }).fill('   ')
  await expect(settings(page).getByRole('status')).toContainText('The value is only spaces.')
  await expect(settings(page).getByRole('button', { name: 'Save secret' })).toBeDisabled()
})

test('repositories: a token already in the vault is used instead of pasting it again', async ({ page }) => {
  await page.request.post('/api/secrets', { data: { name: 'E2E_SHARED_PAT', value: 'ghp_shared-example' } })
  const changes = sent(page, '/api/repos')
  try {
    await page.goto('/settings/repositories')
    const list = settings(page).getByRole('region', { name: 'Repositories' })
    await list.getByRole('button', { name: /Add (a )?repository/ }).first().click()
    await page.getByLabel('Owner').fill('acme')
    await page.getByLabel('Repository', { exact: true }).fill('e2e-shared')
    await page.getByRole('radio', { name: /Personal Access Token/ }).check()
    await page.getByLabel('Token', { exact: true }).selectOption('E2E_SHARED_PAT')
    await expect(page.getByLabel('Access token', { exact: true })).toHaveCount(0)
    await settings(page).locator('.editor-actions').getByRole('button', { name: 'Add repository', exact: true }).click()
    await expect(list.getByRole('button', { name: /e2e-shared/ })).toContainText('Personal Access Token')
    await expect(settings(page)).toContainText('E2E_SHARED_PAT')
    const post = changes.find((c) => c.startsWith('POST')) ?? ''
    expect(post).toContain('"vault_key":"E2E_SHARED_PAT"')
    expect(post).not.toContain('token"')
  } finally {
    await page.request.delete('/api/repos/e2e-shared')
    await page.request.delete('/api/secrets/E2E_SHARED_PAT')
  }
})

test('repositories: a bot account can be changed to another bot account', async ({ page }) => {
  await page.request.post('/api/repos', { data: { id: 'e2e-bot', url: 'https://github.com/acme/e2e-bot.git', vcs_kind: 'github', credential: { kind: 'machine_user', vault_key: 'seal-machine_user-e2e-bot', username: 'old-bot' }, token: 'ghp_old-example' } })
  try {
    await page.goto('/settings/repositories')
    await settings(page).getByRole('region', { name: 'Repositories' }).getByRole('button', { name: /e2e-bot/ }).click()
    await expect(page.getByLabel('Bot account', { exact: true })).toHaveValue('old-bot')
    await settings(page).getByRole('button', { name: 'Change sign-in…' }).click()
    const dialog = page.getByRole('dialog')
    await dialog.getByRole('radio', { name: /Bot account/ }).check()
    await dialog.getByLabel('Bot account', { exact: true }).fill('new-bot')
    await dialog.getByLabel('Access token for the new sign-in').fill('ghp_new-example')
    await dialog.getByRole('button', { name: 'Change sign-in' }).click()
    await expect(dialog).toHaveCount(0)
    await expect(page.getByLabel('Bot account', { exact: true })).toHaveValue('new-bot')
  } finally {
    await page.request.delete('/api/repos/e2e-bot')
  }
})

test('machines: with no other default, local shows as the default', async ({ page }) => {
  await page.request.put('/api/machines/default', { data: { name: null } })
  await page.goto('/machines')
  const local = machines(page).getByRole('button').filter({ hasText: 'local' })
  await expect(local).toContainText('Default')
  await local.click()
  const useIt = page.getByRole('checkbox', { name: 'Use this machine for new sessions' })
  await expect(useIt).toBeChecked()
  await expect(useIt).toBeDisabled()
})

test('machines: an Add that cannot be tested does not point at a Revert the form does not have', async ({ page }) => {
  await page.goto('/machines')
  await machines(page).getByRole('button', { name: 'Add machine' }).click()
  await page.getByLabel('Name', { exact: true }).fill(`e2e-loop-${Date.now()}`)
  await page.getByLabel('Host', { exact: true }).fill('localhost')
  await page.getByLabel('User', { exact: true }).fill('seal')
  await page.getByLabel('Workspace', { exact: true }).fill('/srv/seal')
  // The fixture cannot reach a machine, so the Add stays gated on a test it
  // cannot pass. The form explains why and offers no Revert it does not have.
  await expect(page.getByRole('main', { name: 'Machines' }).getByRole('button', { name: 'Add machine' }).last()).toBeDisabled()
  await expect(page.getByText('Test the connection first: Seal will only save a machine it can reach.')).toBeVisible()
  await expect(page.getByRole('button', { name: 'Revert' })).toHaveCount(0)
})

test("providers: Anthropic's address can be set and cleared again", async ({ page }) => {
  await page.request.post('/api/providers', { data: { name: 'anthropic', api_key: 'sk-ant-example' } })
  const changes = sent(page, '/api/providers/anthropic')
  try {
    await page.goto('/settings/providers')
    await providers(page).getByRole('button', { name: /Anthropic/ }).click()
    const address = page.getByLabel('Address')
    await address.fill('https://proxy.example.com')
    await settings(page).getByRole('button', { name: 'Save changes' }).click()
    await expect(settings(page).getByRole('status').filter({ hasText: 'Saved' })).toBeVisible()
    await address.fill('')
    await settings(page).getByRole('button', { name: 'Save changes' }).click()
    await expect(settings(page).getByRole('button', { name: 'Save changes' })).toBeDisabled()
    await expect(address).toHaveValue('')
    expect(changes).toEqual(['PUT /api/providers/anthropic {"base_url":"https://proxy.example.com"}', 'PUT /api/providers/anthropic {"base_url":""}'])
  } finally {
    await page.request.delete('/api/providers/anthropic')
  }
})
