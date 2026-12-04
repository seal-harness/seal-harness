import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'

const settings = (page: Page) => page.getByRole('main', { name: 'Settings' })

/** Records every request to the settings routes that would change something. */
function writes(page: Page): string[] {
  const seen: string[] = []
  page.on('request', (r) => {
    if (r.method() !== 'GET' && /\/api\/(skills|agents|secrets)/.test(r.url())) seen.push(`${r.method()} ${new URL(r.url()).pathname}`)
  })
  return seen
}

test('the settings menu opens each section by its address', async ({ page }) => {
  await page.goto('/settings?ui=new')
  const menu = page.getByRole('navigation', { name: 'Settings' })
  await expect(menu.locator('[aria-current=page]')).toHaveText('Agents')
  await menu.getByRole('link', { name: 'Skills' }).click()
  await expect(page).toHaveURL(/\/settings\/skills/)
  await expect(menu.locator('[aria-current=page]')).toHaveText('Skills')
  await page.goto('/agents?ui=new')
  await expect(page).toHaveURL(/\/settings\/agents/)
})

test('the agents list shows each agent and a failed load never looks empty', async ({ page }) => {
  const made = await page.request.post('/api/agents', { data: { id: 'e2e-reviewer', provider: 'ollama', model: 'gemma4:31b', system: 'You review changes.', tools: ['FILE_READ'] } })
  expect(made.ok()).toBe(true)
  const changes = writes(page)
  await page.goto('/settings/agents?ui=new')
  const list = settings(page).getByRole('region', { name: 'Agents' })
  await expect(list.getByRole('button', { name: /e2e-reviewer/ })).toContainText('ollama · gemma4:31b')

  let fail = true
  await page.route('**/api/agents', (route) => (fail ? route.fulfill({ status: 500, contentType: 'application/json', body: '{"error":"boom"}' }) : route.continue()))
  await page.reload()
  await expect(list).toContainText('List not loaded')
  await expect(list.getByRole('button')).toHaveCount(0)
  const card = settings(page).getByRole('alert')
  await expect(card).toContainText('Could not load your agents')
  fail = false
  await card.getByRole('button', { name: 'Try again' }).click()
  await expect(list.getByRole('button', { name: /e2e-reviewer/ })).toBeVisible()
  expect(changes).toEqual([])
})

test('an agent opens with its fields, and opening it writes nothing', async ({ page }) => {
  await page.request.post('/api/agents', { data: { id: 'e2e-notes', provider: 'ollama', model: 'gemma4:12b', system: 'You write release notes.', tools: ['FILE_READ', 'SKILL_LOAD'] } })
  const changes = writes(page)
  await page.goto('/settings/agents?ui=new')
  await settings(page).getByRole('button', { name: /e2e-notes/ }).click()
  const head = settings(page).getByRole('heading', { name: 'e2e-notes' })
  await expect(head).toBeVisible()
  await expect(page.getByLabel('Instructions')).toHaveValue('You write release notes.')
  await expect(page.getByRole('checkbox', { name: 'FILE_READ' })).toBeChecked()
  await expect(page.getByRole('checkbox', { name: 'SKILL_LOAD' })).toBeChecked()
  // SKILL_LOAD is an old name Seal no longer offers; FILE_READ is on Seal's own list.
  await expect(settings(page)).toContainText("Not in Seal's list of tools: SKILL_LOAD.")
  expect(((await (await page.request.get('/api/tools')).json()) as { name: string }[]).map((t) => t.name)).toContain('FILE_READ')
  await expect(settings(page).getByRole('button', { name: 'Save changes' })).toBeDisabled()
  await page.reload()
  await expect(head).toBeVisible()
  expect(changes).toEqual([])
})

/** A skill made through the API. */
async function skill(page: Page, id: string, group: string | null, description: string, body = 'Do it well.'): Promise<void> {
  const made = await page.request.post('/api/skills', { data: { id, group, description, body } })
  expect(made.ok()).toBe(true)
}

test('skills are listed by group and one opens with its instructions', async ({ page }) => {
  await skill(page, 'e2e-release/changelog-entry', 'e2e-release', 'Add one changelog line per merged change', '# Changelog\n\nOne line per change.')
  await skill(page, 'e2e-loose', null, 'A skill without a group')
  const changes = writes(page)
  await page.goto('/settings/skills?ui=new')
  const list = settings(page).getByRole('region', { name: 'Skills' })
  await expect(list).toContainText('e2e-release')
  await list.getByRole('button', { name: /changelog-entry/ }).click()
  await expect(settings(page).getByRole('heading', { name: 'changelog-entry' })).toBeVisible()
  await expect(page.getByLabel('Name')).toHaveValue('changelog-entry')
  await expect(page.getByLabel('Instructions')).toHaveValue('# Changelog\n\nOne line per change.')
  expect(changes).toEqual([])
})

test('an edit is marked unsaved, kept after leaving and reloading, and Revert drops it', async ({ page }) => {
  await skill(page, 'e2e-drafts', null, 'Draft me', 'Original text')
  const changes = writes(page)
  await page.goto('/settings/skills?ui=new')
  const list = settings(page).getByRole('region', { name: 'Skills' })
  await list.getByRole('button', { name: /e2e-drafts/ }).click()
  await page.getByLabel('Instructions').fill('Original text\nwith a second line')
  await expect(list.getByRole('button', { name: /e2e-drafts/ })).toContainText('Unsaved')
  await expect(settings(page).getByRole('status')).toContainText('not saved yet')
  await page.getByRole('navigation', { name: 'Settings' }).getByRole('link', { name: 'Agents' }).click()
  await page.getByRole('navigation', { name: 'Settings' }).getByRole('link', { name: 'Skills' }).click()
  await expect(page.getByLabel('Instructions')).toHaveValue('Original text\nwith a second line')
  await page.reload()
  await expect(page.getByLabel('Instructions')).toHaveValue('Original text\nwith a second line')
  await settings(page).getByRole('button', { name: 'Revert' }).click()
  await expect(page.getByLabel('Instructions')).toHaveValue('Original text')
  await expect(list.getByRole('button', { name: /e2e-drafts/ })).not.toContainText('Unsaved')
  expect(changes).toEqual([])
})

test('closing the tab with an unsaved edit asks first', async ({ page }) => {
  await skill(page, 'e2e-leave', null, 'Leave me', 'Text')
  await page.goto('/settings/skills?ui=new')
  await settings(page).getByRole('button', { name: /e2e-leave/ }).click()
  await page.getByLabel('Description').fill('Changed')
  const asked = page.waitForEvent('dialog')
  await page.close({ runBeforeUnload: true })
  const dialog = await asked
  expect(dialog.type()).toBe('beforeunload')
  await dialog.accept()
})

test('Save stores the edit, says when, and the gateway has it', async ({ page }) => {
  await skill(page, 'e2e-save/style', 'e2e-save', 'Style rules', 'Old rules')
  await page.goto('/settings/skills?ui=new')
  const list = settings(page).getByRole('region', { name: 'Skills' })
  await list.getByRole('button', { name: /style/ }).click()
  await page.getByLabel('Instructions').fill('New rules\n\n- one\n- two')
  await settings(page).getByRole('button', { name: 'Save changes' }).click()
  await expect(settings(page).getByRole('status')).toHaveText(/^Saved \d\d:\d\d$/)
  await expect(list.getByRole('button', { name: /style/ })).not.toContainText('Unsaved')
  const stored = await (await page.request.get('/api/skills/' + encodeURIComponent('user/e2e-save/style'))).json()
  expect(stored).toMatchObject({ body: 'New rules\n\n- one\n- two', group: 'e2e-save' })
  await page.reload()
  await expect(page.getByLabel('Instructions')).toHaveValue('New rules\n\n- one\n- two')
})

test('a refused save shows why, keeps the edits, and saving again works', async ({ page }) => {
  await skill(page, 'e2e-refused', null, 'Refuse me', 'Before')
  await page.goto('/settings/skills?ui=new')
  await settings(page).getByRole('button', { name: /e2e-refused/ }).click()
  await page.getByLabel('Instructions').fill('After')
  let refuse = true
  await page.route('**/api/skills/*', (route) => (refuse && route.request().method() === 'PUT'
    ? route.fulfill({ status: 400, contentType: 'application/json', body: '{"error":"invalid JSON body"}' })
    : route.continue()))
  await settings(page).getByRole('button', { name: 'Save changes' }).click()
  const card = settings(page).getByRole('alert')
  await expect(card).toContainText('Your changes were not saved')
  await expect(card).toContainText('invalid JSON body')
  await expect(page.getByLabel('Instructions')).toHaveValue('After')
  refuse = false
  await settings(page).getByRole('button', { name: 'Save changes' }).click()
  await expect(settings(page).getByRole('status')).toHaveText(/^Saved/)
  await expect(card).toHaveCount(0)
})

test('a new skill is created only by Create skill, refuses a name in use, and opens once made', async ({ page }) => {
  await skill(page, 'e2e-taken', null, 'Already here')
  const changes = writes(page)
  await page.goto('/settings/skills?ui=new')
  const list = settings(page).getByRole('region', { name: 'Skills' })
  await list.getByRole('button', { name: 'New skill' }).click()
  await expect(list.getByRole('button', { name: /New skill.*Not created/ })).toBeVisible()
  const create = settings(page).getByRole('button', { name: 'Create skill' })
  await expect(create).toBeDisabled()
  await page.getByLabel('Name').fill('e2e-taken')
  await page.getByLabel('Description').fill('Fresh')
  await page.getByLabel('Instructions').fill('Fresh instructions')
  await expect(settings(page).getByRole('status')).toContainText('Another skill is already called e2e-taken')
  await expect(create).toBeDisabled()
  await page.getByLabel('Name').fill('e2e-fresh')
  await page.reload()
  await expect(page.getByLabel('Name')).toHaveValue('e2e-fresh')
  expect(changes).toEqual([])
  await create.click()
  await expect(settings(page).getByRole('heading', { name: 'e2e-fresh' })).toBeVisible()
  await expect(page.getByLabel('Instructions')).toHaveValue('Fresh instructions')
  expect(changes).toEqual(['POST /api/skills'])
})

test('Delete asks first, removes only the chosen skill, and Cancel sends nothing', async ({ page }) => {
  await skill(page, 'e2e-del-a/twin', 'e2e-del-a', 'First twin')
  await skill(page, 'e2e-del-b/twin', 'e2e-del-b', 'Second twin')
  const changes = writes(page)
  await page.goto('/settings/skills?ui=new')
  const list = settings(page).getByRole('region', { name: 'Skills' })
  await list.getByRole('button', { name: /First twin/ }).click()
  await settings(page).getByRole('button', { name: 'Delete skill' }).click()
  const dialog = page.getByRole('dialog', { name: 'Delete twin?' })
  await expect(dialog).not.toContainText('user/e2e-del-b/twin')
  await dialog.getByRole('button', { name: 'Cancel' }).click()
  await expect(dialog).toHaveCount(0)
  expect(changes).toEqual([])
  await settings(page).getByRole('button', { name: 'Delete skill' }).click()
  await dialog.getByRole('button', { name: 'Delete skill' }).click()
  await expect(dialog).toHaveCount(0)
  await expect(list.getByRole('button', { name: /First twin/ })).toHaveCount(0)
  await expect(list.getByRole('button', { name: /Second twin/ })).toHaveCount(1)
  expect(changes).toEqual(['DELETE /api/skills/user%2Fe2e-del-a%2Ftwin'])
})

test('a secret shows only its name; a new value is sent once and the field is cleared', async ({ page }) => {
  const made = await page.request.post('/api/secrets', { data: { name: 'E2E_TOKEN', value: 'first-example-value' } })
  expect(made.ok()).toBe(true)
  const bodies: string[] = []
  page.on('request', (r) => { if (r.url().includes('/api/secrets') && r.method() !== 'GET') bodies.push(`${r.method()} ${new URL(r.url()).pathname} ${r.postData() ?? ''}`) })
  await page.goto('/settings/secrets?ui=new')
  const list = settings(page).getByRole('region', { name: 'Secrets' })
  await list.getByRole('button', { name: 'E2E_TOKEN' }).click()
  await expect(settings(page)).not.toContainText('first-example-value')
  const field = page.getByLabel('New value')
  await expect(field).toHaveAttribute('type', 'password')
  await expect(field).toHaveValue('')
  await field.fill('second-example-value')
  await settings(page).getByRole('button', { name: 'Replace value' }).click()
  await expect(settings(page).getByRole('status')).toHaveText(/^Saved/)
  await expect(field).toHaveValue('')
  expect(bodies).toEqual(['PUT /api/secrets/E2E_TOKEN {"value":"second-example-value"}'])
  expect(await page.evaluate(() => JSON.stringify({ ...sessionStorage, ...localStorage }))).not.toContain('example-value')
})

test('deleting a secret says Seal cannot tell what uses it, and Cancel sends nothing', async ({ page }) => {
  await page.request.post('/api/secrets', { data: { name: 'E2E_DOOMED', value: 'example-value' } })
  const changes = writes(page)
  await page.goto('/settings/secrets?ui=new')
  const list = settings(page).getByRole('region', { name: 'Secrets' })
  await list.getByRole('button', { name: 'E2E_DOOMED' }).click()
  await settings(page).getByRole('button', { name: 'Delete secret' }).click()
  const dialog = page.getByRole('dialog', { name: 'Delete E2E_DOOMED?' })
  await expect(dialog).toContainText("Seal can't tell what uses this secret")
  await page.keyboard.press('Escape')
  await expect(dialog).toHaveCount(0)
  expect(changes).toEqual([])
  await settings(page).getByRole('button', { name: 'Delete secret' }).click()
  await dialog.getByRole('button', { name: 'Delete secret' }).click()
  await expect(list.getByRole('button', { name: 'E2E_DOOMED' })).toHaveCount(0)
  expect(changes).toEqual(['DELETE /api/secrets/E2E_DOOMED'])
})

test('adding a secret with a name in use asks before replacing it; Cancel sends nothing', async ({ page }) => {
  await page.request.post('/api/secrets', { data: { name: 'E2E_SHARED', value: 'example-value' } })
  const changes = writes(page)
  await page.goto('/settings/secrets?ui=new')
  const list = settings(page).getByRole('region', { name: 'Secrets' })
  await list.getByRole('button', { name: 'Add secret' }).click()
  await page.getByLabel('Name').fill('E2E_SHARED')
  await page.getByLabel('Value').fill('replacement-example')
  await expect(settings(page)).toContainText('A secret with this name already exists')
  await settings(page).getByRole('button', { name: 'Save secret' }).click()
  const dialog = page.getByRole('dialog', { name: 'Replace E2E_SHARED?' })
  await dialog.getByRole('button', { name: 'Cancel' }).click()
  expect(changes).toEqual([])
  await settings(page).getByRole('button', { name: 'Save secret' }).click()
  await dialog.getByRole('button', { name: 'Replace value' }).click()
  await expect(settings(page).getByRole('heading', { name: 'E2E_SHARED' })).toBeVisible()
  expect(changes).toEqual(['PUT /api/secrets/E2E_SHARED'])

  await list.getByRole('button', { name: 'Add secret' }).click()
  await page.getByLabel('Name').fill('E2E_FRESH')
  await page.getByLabel('Value').fill('fresh-example')
  await settings(page).getByRole('button', { name: 'Save secret' }).click()
  await expect(list.getByRole('button', { name: 'E2E_FRESH' })).toBeVisible()
  expect(changes).toEqual(['PUT /api/secrets/E2E_SHARED', 'POST /api/secrets'])
})

/** Every request to a route under `prefix` that would change something, with its body. */
function sent(page: Page, prefix: string): string[] {
  const seen: string[] = []
  page.on('request', (r) => {
    if (r.method() !== 'GET' && new URL(r.url()).pathname.startsWith(prefix)) seen.push(`${r.method()} ${new URL(r.url()).pathname} ${r.postData() ?? ''}`.trim())
  })
  return seen
}

test('providers: only the set-up ones are listed, and New provider offers the rest', async ({ page }) => {
  const changes = sent(page, '/api/providers')
  await page.goto('/settings/providers?ui=new')
  const list = settings(page).getByRole('region', { name: 'Providers' })
  const ollama = list.getByRole('button', { name: /Ollama \(local\)/ })
  await expect(ollama).toContainText('Default')
  await expect(ollama).toContainText('Running')
  await expect(settings(page).getByRole('heading', { name: 'Ollama (local)' })).toBeVisible()
  await expect(page.getByLabel('Use this provider for new sessions')).toBeChecked()
  await expect(list).not.toContainText('Not set up yet')
  await expect(list.getByRole('button', { name: /OpenRouter/ })).toHaveCount(0)
  await settings(page).getByRole('button', { name: 'New provider', exact: true }).click()
  await expect(page.getByLabel('Provider', { exact: true }).locator('option', { hasText: 'OpenRouter' })).toHaveCount(1)
  await expect(page.getByLabel('Provider', { exact: true }).locator('option', { hasText: 'OpenAI-compatible' })).toHaveCount(1)
  expect(changes).toEqual([])
})

test('providers: Test connection checks the saved setup and says what it found', async ({ page }) => {
  await page.goto('/settings/providers?ui=new')
  await settings(page).getByRole('region', { name: 'Providers' }).getByRole('button', { name: /Ollama \(local\)/ }).click()
  await settings(page).getByRole('button', { name: 'Test connection' }).click()
  // Ollama on this machine needs no key, so the test says only that it answered.
  await expect(settings(page).getByRole('status').filter({ hasText: 'Ollama (local) answered' })).toContainText(/\d+ models?/, { timeout: 20_000 })
})

test('providers: after Save, Test connection shows its own result, and a failed test is not shown as Running', async ({ page }) => {
  await page.goto('/settings/providers?ui=new')
  const list = settings(page).getByRole('region', { name: 'Providers' })
  await list.getByRole('button', { name: /Ollama \(local\)/ }).click()
  const address = page.getByLabel('Address')
  const before = await address.inputValue()
  expect(before).not.toBe('')
  const head = settings(page).locator('.editor .page-head')
  const status = settings(page).locator('.editor-status')
  try {
    await address.fill('http://127.0.0.1:9')
    await settings(page).getByRole('button', { name: 'Save changes' }).click()
    await expect(status).toContainText('Saved')
    await settings(page).getByRole('button', { name: 'Test connection' }).click()
    await expect(status).toContainText('Test failed', { timeout: 20_000 })
    await expect(status).not.toContainText('Saved')
    await expect(head).not.toContainText('Running')
    await expect(head).toContainText('Test failed')
  } finally {
    await page.request.put('/api/providers/ollama', { data: { base_url: before } })
  }
  await page.reload()
  await list.getByRole('button', { name: /Ollama \(local\)/ }).click()
  await expect(address).toHaveValue(before)
  await settings(page).getByRole('button', { name: 'Test connection' }).click()
  await expect(status).toContainText('answered', { timeout: 20_000 })
})

test('providers: a key is sent once on create, never shown, and removing takes only that provider', async ({ page }) => {
  const changes = sent(page, '/api/providers')
  await page.goto('/settings/providers?ui=new')
  const list = settings(page).getByRole('region', { name: 'Providers' })
  await settings(page).getByRole('button', { name: 'New provider', exact: true }).click()
  await page.getByLabel('Provider', { exact: true }).selectOption('openrouter')
  const create = settings(page).getByRole('button', { name: 'Create provider' })
  await page.getByLabel('API key').fill('   ')
  await expect(create).toBeDisabled()
  await page.getByLabel('API key').fill('sk-or-example-key')
  await expect(page.getByLabel('API key')).toHaveAttribute('type', 'password')
  await create.click()
  const row = list.getByRole('button', { name: /OpenRouter/ }).first()
  await expect(row).toContainText('Key saved')
  await expect(settings(page).getByRole('heading', { name: 'OpenRouter' })).toBeVisible()
  await expect(page.getByLabel('API key')).toHaveValue('')
  await expect(settings(page)).not.toContainText('sk-or-example-key')
  expect(changes.filter((c) => c.includes('sk-or-example-key'))).toHaveLength(1)
  expect(await page.evaluate(() => JSON.stringify({ ...sessionStorage, ...localStorage }))).not.toContain('example-key')

  // A refused removal changes nothing.
  let refuse = true
  await page.route('**/api/providers/openrouter', (route) => (refuse && route.request().method() === 'DELETE'
    ? route.fulfill({ status: 500, contentType: 'application/json', body: JSON.stringify({ error: "the provider's key could not be removed from the vault; nothing was changed" }) })
    : route.continue()))
  await settings(page).getByRole('button', { name: 'Remove provider' }).click()
  const dialog = page.getByRole('dialog', { name: 'Remove OpenRouter?' })
  await expect(dialog).toContainText('Other providers and secrets are not touched')
  await dialog.getByRole('button', { name: 'Remove provider' }).click()
  await expect(settings(page).getByRole('alert')).toContainText('nothing was changed')
  await expect(row).toContainText('Key saved')

  refuse = false
  await settings(page).getByRole('button', { name: 'Remove provider' }).click()
  await dialog.getByRole('button', { name: 'Remove provider' }).click()
  await expect(list.getByRole('button', { name: /OpenRouter/ })).toHaveCount(0)
  await expect(list.getByRole('button', { name: /Ollama \(local\)/ })).toContainText('Default')
  expect(changes.filter((c) => c.startsWith('DELETE'))).toEqual(['DELETE /api/providers/openrouter', 'DELETE /api/providers/openrouter'])
})

test('providers: choosing the provider for new sessions is its own action', async ({ page }) => {
  await page.request.post('/api/providers', { data: { name: 'openai', api_key: 'sk-openai-example' } })
  const changes = sent(page, '/api/providers')
  await page.goto('/settings/providers?ui=new')
  const list = settings(page).getByRole('region', { name: 'Providers' })
  await list.getByRole('button', { name: /OpenAI/ }).first().click()
  await page.getByLabel('Use this provider for new sessions').click()
  await expect(list.getByRole('button', { name: /OpenAI/ }).first()).toContainText('Default')
  await expect(page.getByLabel('Use this provider for new sessions')).toBeChecked()
  expect(changes).toEqual(['PUT /api/providers/default {"provider":"openai"}'])

  // Put things back for the specs after this one.
  await list.getByRole('button', { name: /Ollama \(local\)/ }).click()
  await page.getByLabel('Use this provider for new sessions').click()
  await expect(list.getByRole('button', { name: /Ollama \(local\)/ })).toContainText('Default')
  await page.request.delete('/api/providers/openai')
})

test('providers: a provider whose key sits in a locked vault says so and offers to reopen it', async ({ page }) => {
  await page.route('**/api/providers/all', async (route) => {
    const res = await route.fetch()
    const rows = (await res.json()) as { name: string; authStatus: string }[]
    await route.fulfill({ response: res, json: rows.map((r) => (r.name === 'openai' ? { ...r, authStatus: 'vault-locked' } : r)) })
  })
  const reopened: string[] = []
  await page.route('**/api/setup/vault/reopen', (route) => { reopened.push(route.request().method()); return route.fulfill({ status: 200, contentType: 'application/json', body: '{}' }) })
  try {
    await page.goto('/settings/providers?ui=new')
    const list = settings(page).getByRole('region', { name: 'Providers' })
    const row = list.getByRole('button', { name: /^OpenAI/ }).first()
    await expect(row).toContainText('Vault locked')
    await row.click()
    const card = settings(page).getByRole('alert').filter({ hasText: 'The vault is locked' })
    await expect(card).toContainText('Nothing is lost')
    await card.getByRole('button', { name: 'Reopen the vault' }).click()
    await expect.poll(() => reopened).toEqual(['POST'])
  } finally {
    // The /api/providers/all handler reads a fetched response before
    // fulfilling. Left registered, it can still be between route.fetch() and
    // res.json() when the test ends; Playwright then disposes that response
    // and the handler fails with "apiResponse.json: Response has been
    // disposed". Unrouting first, ignoring errors from a request already
    // cancelled, lets it drain.
    await page.unrouteAll({ behavior: 'ignoreErrors' })
  }
})

test('secrets: a locked vault is not shown as an empty list, and Reopen the vault loads the names again', async ({ page }) => {
  expect((await page.request.post('/api/secrets', { data: { name: 'E2E_REOPENED', value: 'example-value' } })).ok()).toBe(true)
  let locked = true
  await page.route('**/api/secrets', (route) => (locked && route.request().method() === 'GET'
    ? route.fulfill({ status: 500, contentType: 'application/json', body: '{"error":"vault locked — run /vault unlock","code":"vault_locked"}' })
    : route.continue()))
  await page.route('**/api/setup/vault/reopen', (route) => { locked = false; return route.fulfill({ status: 200, contentType: 'application/json', body: '{}' }) })
  await page.goto('/settings/secrets?ui=new')
  const list = settings(page).getByRole('region', { name: 'Secrets' })
  await expect(list).toContainText('Not shown: the vault is locked')
  await expect(list.getByRole('button', { name: 'Add secret' })).toHaveCount(0)
  await settings(page).getByRole('button', { name: 'Reopen the vault' }).click()
  await expect(list.getByRole('button', { name: 'E2E_REOPENED' })).toBeVisible()
})

test('providers: a save refused because the settings file is unreadable says to fix the file, not to save again', async ({ page }) => {
  // The gateway's own answer when it can't read its settings file (503, code settings_unreadable).
  await page.route('**/api/providers/ollama', (route) => (route.request().method() === 'PUT'
    ? route.fulfill({ status: 503, contentType: 'application/json', body: JSON.stringify({ error: "Seal can't read its settings file, so nothing was shown or changed. Fix the file, then try again.", code: 'settings_unreadable' }) })
    : route.continue()))
  await page.goto('/settings/providers?ui=new')
  await settings(page).getByRole('region', { name: 'Providers' }).getByRole('button', { name: /Ollama \(local\)/ }).click()
  await page.getByLabel('Address').fill('http://127.0.0.1:9')
  await settings(page).getByRole('button', { name: 'Save changes' }).click()
  const card = settings(page).getByRole('alert').filter({ hasText: 'Your changes were not saved' })
  await expect(card).toContainText('Fix the settings file on the machine Seal runs on, then save again.')
  await expect(card).not.toContainText('A short interruption')
  await expect(page.getByLabel('Address')).toHaveValue('http://127.0.0.1:9')
})

test('repositories: add one with an access token, which is sent once and never shown', async ({ page }) => {
  const changes = sent(page, '/api/repos')
  await page.goto('/settings/repositories?ui=new')
  const list = settings(page).getByRole('region', { name: 'Repositories' })
  await list.getByRole('button', { name: /Add (a )?repository/ }).first().click()
  const create = settings(page).locator('.editor-actions').getByRole('button', { name: 'Add repository', exact: true })
  await expect(create).toBeDisabled()
  // Pasting a full address fills in owner and name.
  await page.getByLabel('Owner').evaluate((el) => {
    const data = new DataTransfer()
    data.setData('text', 'https://github.com/acme/e2e-tools.git')
    el.dispatchEvent(new ClipboardEvent('paste', { clipboardData: data, bubbles: true, cancelable: true }))
  })
  await expect(page.getByLabel('Owner')).toHaveValue('acme')
  await expect(page.getByLabel('Repository', { exact: true })).toHaveValue('e2e-tools')
  await page.getByRole('radio', { name: /Access token/ }).check()
  await page.getByLabel('Access token', { exact: true }).fill('ghp_example-token')
  await create.click()
  const row = list.getByRole('button', { name: /e2e-tools/ })
  await expect(row).toContainText('Access token')
  await expect(row).toContainText('github.com/acme/e2e-tools')
  await expect(settings(page).getByRole('heading', { name: 'e2e-tools' })).toBeVisible()
  await expect(page.getByLabel('New access token')).toHaveValue('')
  await expect(settings(page)).not.toContainText('ghp_example-token')
  expect(changes.filter((c) => c.includes('ghp_example-token'))).toHaveLength(1)
  expect(await page.evaluate(() => JSON.stringify({ ...sessionStorage, ...localStorage }))).not.toContain('example-token')

  // The same name under another owner gets its own name in Seal; a name in use is refused before anything is sent.
  await list.getByRole('button', { name: /Add (a )?repository/ }).first().click()
  await page.getByLabel('Owner').fill('other')
  await page.getByLabel('Repository', { exact: true }).fill('e2e-tools')
  await expect(page.getByLabel('Name in Seal')).toHaveValue('other-e2e-tools')
  await page.getByLabel('Name in Seal').fill('e2e-tools')
  await expect(settings(page).getByRole('status')).toContainText('already set up')
  await expect(create).toBeDisabled()
  // The repository was created once; its access check is not a change.
  expect(changes.filter((c) => c.startsWith('POST') && !c.includes('/check'))).toHaveLength(1)
})

test('repositories: the address can change while the sign-in stays; removing says what is left behind', async ({ page }) => {
  await page.request.post('/api/repos', { data: { id: 'e2e-docs', url: 'https://github.com/acme/e2e-docs.git', vcs_kind: 'github', credential: { kind: 'pat', vault_key: 'seal-pat-e2e-docs' }, token: 'ghp_docs-example' } })
  const changes = sent(page, '/api/repos')
  await page.goto('/settings/repositories?ui=new')
  const list = settings(page).getByRole('region', { name: 'Repositories' })
  await list.getByRole('button', { name: /e2e-docs/ }).click()
  await expect(page.getByRole('radio', { name: /Access token/ })).toBeChecked()
  await expect(page.getByRole('radio', { name: /Deploy key/ })).toBeDisabled()
  await page.getByLabel('Owner').fill('acme-docs')
  await settings(page).getByRole('button', { name: 'Save changes' }).click()
  await expect(settings(page).locator('.editor-actions').getByRole('status')).toHaveText(/^Saved/)
  expect(changes.filter((c) => !c.includes('/check'))).toEqual(['PUT /api/repos/e2e-docs {"url":"https://github.com/acme-docs/e2e-docs.git","vcs_kind":"github","credential":{"kind":"pat","vault_key":"seal-pat-e2e-docs"}}'])

  await settings(page).getByRole('button', { name: 'Remove repository' }).click()
  const dialog = page.getByRole('dialog', { name: 'Remove e2e-docs?' })
  await expect(dialog).toContainText('stays in the vault as the secret seal-pat-e2e-docs')
  await dialog.getByRole('button', { name: 'Cancel' }).click()
  const edits = () => changes.filter((c) => !c.includes('/check'))
  expect(edits()).toHaveLength(1)
  await settings(page).getByRole('button', { name: 'Remove repository' }).click()
  await dialog.getByRole('button', { name: 'Remove repository' }).click()
  await expect(list.getByRole('button', { name: /e2e-docs/ })).toHaveCount(0)
  expect(edits()[1]).toBe('DELETE /api/repos/e2e-docs')
})

test('repositories: a sign-in change asks first, is one change, and the old token goes only after the new one is stored', async ({ page }) => {
  await page.request.post('/api/repos', { data: { id: 'e2e-swap', url: 'https://github.com/acme/e2e-swap.git', vcs_kind: 'github', credential: { kind: 'pat', vault_key: 'seal-pat-e2e-swap' }, token: 'ghp_swap-old-example' } })
  const changes = sent(page, '/api/repos')
  await page.goto('/settings/repositories?ui=new')
  const list = settings(page).getByRole('region', { name: 'Repositories' })
  await list.getByRole('button', { name: /e2e-swap/ }).click()
  await settings(page).getByRole('button', { name: 'Change sign-in…' }).click()
  const dialog = page.getByRole('dialog', { name: 'Change how Seal signs in to e2e-swap?' })
  await expect(dialog).toContainText('If a step fails, the repository keeps signing in as it does now.')
  await expect(dialog.getByRole('button', { name: 'Change sign-in' })).toBeDisabled()
  await dialog.getByLabel('Bot account', { exact: true }).fill('seal-bot')
  await dialog.getByLabel('Access token for the new sign-in').fill('ghp_swap-new-example')
  await dialog.getByRole('button', { name: 'Cancel' }).click()
  expect(changes).toEqual([])

  await settings(page).getByRole('button', { name: 'Change sign-in…' }).click()
  await dialog.getByLabel('Bot account', { exact: true }).fill('seal-bot')
  await dialog.getByLabel('Access token for the new sign-in').fill('ghp_swap-new-example')
  await dialog.getByRole('button', { name: 'Change sign-in' }).click()
  await expect(dialog).toHaveCount(0)
  await expect(list.getByRole('button', { name: /e2e-swap/ })).toContainText('Bot account')
  await expect(page.getByLabel('Bot account', { exact: true })).toHaveValue('seal-bot')
  expect(changes.filter((c) => !c.includes('/check'))).toHaveLength(1)
  const stored = await (await page.request.get('/api/repos/e2e-swap')).json()
  expect(stored).toMatchObject({ credential: { kind: 'machine_user', vault_key: 'seal-machine_user-e2e-swap', username: 'seal-bot' } })
  const secrets = JSON.stringify(await (await page.request.get('/api/secrets')).json())
  expect(secrets).toContain('seal-machine_user-e2e-swap')
  expect(secrets).not.toContain('seal-pat-e2e-swap')
  await expect(settings(page)).not.toContainText('ghp_swap-new-example')
})

test('access: passkeys are listed with where they work, and switching off is left to the terminal', async ({ page }) => {
  const changes = sent(page, '/api/auth/credentials')
  await page.goto('/settings/access?ui=new')
  const list = settings(page).getByRole('region', { name: 'Passkeys' })
  await expect(list.getByRole('button').filter({ hasText: 'Works here' })).toHaveCount(1)
  await expect(settings(page)).toContainText('Access control is on')
  await expect(settings(page)).toContainText('seal access-control disable --yes')
  await expect(settings(page).getByRole('button', { name: /Switch access control off/ })).toHaveCount(0)
  // The only passkey that works here can't be removed.
  await expect(settings(page).getByRole('button', { name: 'Remove passkey' })).toBeDisabled()
  await page.getByLabel('Name').fill('E2E laptop')
  await settings(page).getByRole('button', { name: 'Save name' }).click()
  await expect(settings(page).getByRole('status').first()).toHaveText(/^Saved/)
  await expect(list.getByRole('button', { name: /E2E laptop/ })).toBeVisible()
  expect(changes).toHaveLength(1)
  expect(changes[0]).toMatch(/^PUT \/api\/auth\/credentials\/.+ \{"label":"E2E laptop"\}$/)
})

test('access: a failed sign-out keeps this browser signed in and says so', async ({ page }) => {
  await page.route('**/api/auth/logout', (route) => route.fulfill({ status: 500, contentType: 'application/json', body: '{"error":"boom"}' }))
  await page.goto('/settings/access?ui=new')
  await settings(page).getByRole('button', { name: 'Sign out' }).click()
  await expect(settings(page).getByRole('alert')).toContainText('This browser is still signed in')
  await expect(settings(page).getByRole('region', { name: 'Passkeys' })).toBeVisible()
})

test('access: Add a passkey offers a one-time link and adding on this computer, and nothing is sent until asked', async ({ page }) => {
  const changes = sent(page, '/api/auth')
  await page.goto('/settings/access?ui=new')
  await settings(page).getByRole('region', { name: 'Passkeys' }).getByRole('button', { name: 'Add a passkey' }).click()
  await expect(settings(page).getByRole('heading', { name: 'Add a passkey' })).toBeVisible()
  await expect(settings(page).getByRole('button', { name: 'Make a one-time link' })).toBeEnabled()
  await expect(settings(page).getByRole('button', { name: 'Add a passkey on this computer' })).toBeEnabled()
  await expect(settings(page).getByRole('button', { name: /Cancel link/ })).toHaveCount(0)
  expect(changes).toEqual([])
})

test('live: a change made elsewhere shows on the open lists without a reload', async ({ page }) => {
  await page.goto('/settings/skills?ui=new')
  const skills = settings(page).getByRole('region', { name: 'Skills' })
  await expect(skills).toHaveAttribute('data-loaded', 'true')
  // Made through the API, as another tab or the CLI would.
  await skill(page, 'e2e-live-made', null, 'Made in another tab')
  await expect(skills.getByRole('button', { name: /e2e-live-made/ })).toContainText('Made in another tab')
  await page.request.delete('/api/skills/' + encodeURIComponent('user/e2e-live-made'))
  await expect(skills.getByRole('button', { name: /e2e-live-made/ })).toHaveCount(0)

  await page.getByRole('navigation', { name: 'Settings' }).getByRole('link', { name: 'Agents' }).click()
  const agents = settings(page).getByRole('region', { name: 'Agents' })
  await expect(agents).toHaveAttribute('data-loaded', 'true')
  await page.request.post('/api/agents', { data: { id: 'e2e-live-agent', provider: 'ollama', model: 'gemma4:12b', system: 'Live.', tools: [] } })
  await expect(agents.getByRole('button', { name: /e2e-live-agent/ })).toContainText('gemma4:12b')

  await page.request.post('/api/repos', { data: { id: 'e2e-live-repo', url: 'https://github.com/acme/e2e-live-repo.git', vcs_kind: 'github', credential: { kind: 'pat', vault_key: 'seal-pat-e2e-live-repo' }, token: 'ghp_live-example' } })
  await page.getByRole('navigation', { name: 'Settings' }).getByRole('link', { name: 'Repositories' }).click()
  const repos = settings(page).getByRole('region', { name: 'Repositories' })
  const row = repos.getByRole('button', { name: /e2e-live-repo/ })
  await expect(row).toContainText('github.com/acme/e2e-live-repo')
  await page.request.put('/api/repos/e2e-live-repo', { data: { url: 'https://github.com/elsewhere/e2e-live-repo.git', vcs_kind: 'github', credential: { kind: 'pat', vault_key: 'seal-pat-e2e-live-repo' } } })
  await expect(row).toContainText('github.com/elsewhere/e2e-live-repo')
})

test('live: a provider set up or removed elsewhere shows on the open list without a reload', async ({ page }) => {
  await page.goto('/settings/providers?ui=new')
  const providers = settings(page).getByRole('region', { name: 'Providers' })
  await expect(providers).toHaveAttribute('data-loaded', 'true')
  const made = await page.request.post('/api/providers', { data: { name: 'e2e-live-vllm', type: 'openai-compatible', api_key: 'sk-live-example', base_url: 'http://127.0.0.1:9/v1' } })
  expect(made.ok()).toBe(true)
  await expect(providers.getByRole('button', { name: /e2e-live-vllm/ })).toBeVisible()
  expect((await page.request.delete('/api/providers/e2e-live-vllm')).ok()).toBe(true)
  await expect(providers.getByRole('button', { name: /e2e-live-vllm/ })).toHaveCount(0)
})

test('live: secrets and passkeys changed elsewhere show on the open page without a reload', async ({ page }) => {
  await page.goto('/settings/secrets?ui=new')
  const secrets = settings(page).getByRole('region', { name: 'Secrets' })
  await expect(secrets).toHaveAttribute('data-loaded', 'true')
  expect((await page.request.post('/api/secrets', { data: { name: 'E2E_LIVE_SECRET', value: 'live-example-value' } })).ok()).toBe(true)
  await expect(secrets.getByRole('button', { name: 'E2E_LIVE_SECRET' })).toBeVisible()
  expect((await page.request.delete('/api/secrets/E2E_LIVE_SECRET')).ok()).toBe(true)
  await expect(secrets.getByRole('button', { name: 'E2E_LIVE_SECRET' })).toHaveCount(0)

  await page.goto('/settings/access?ui=new')
  const passkeys = settings(page).getByRole('region', { name: 'Passkeys' })
  await expect(passkeys.getByRole('button').filter({ hasText: 'Works here' })).toHaveCount(1)
  const [mine] = (await (await page.request.get('/api/auth/credentials')).json()) as { id: string; label: string }[]
  expect(mine).toBeDefined()
  try {
    expect((await page.request.put('/api/auth/credentials/' + encodeURIComponent(mine!.id), { data: { label: 'Renamed in another tab' } })).ok()).toBe(true)
    await expect(passkeys.getByRole('button', { name: /Renamed in another tab/ })).toBeVisible()
  } finally {
    await page.request.put('/api/auth/credentials/' + encodeURIComponent(mine!.id), { data: { label: mine!.label || 'E2E passkey' } })
  }
})

test('live: attachment limits changed elsewhere reach an open message box without a reload', async ({ page }) => {
  try {
    const id = (await (await page.request.post('/api/sessions/new', { data: {} })).json()).session_id as string
    const loaded = page.waitForResponse((r) => r.url().endsWith('/api/settings/attachments') && r.request().method() === 'GET')
    await page.goto(`/sessions/${id}?ui=new`)
    await loaded
    // The message box loads the limits again when the gateway says they changed.
    const reloaded = page.waitForResponse((r) => r.url().endsWith('/api/settings/attachments') && r.request().method() === 'GET')
    expect((await page.request.put('/api/settings/attachments', { data: { maxFileMb: 1 } })).ok()).toBe(true)
    await reloaded
    await page.locator('input[type=file][multiple]').setInputFiles({ name: 'big.bin', mimeType: 'application/octet-stream', buffer: Buffer.alloc(1024 * 1024 + 1) })
    await expect(page.locator('.composer')).toContainText('big.bin is larger than 1 MB, so it was not added.')
  } finally {
    await page.request.put('/api/settings/attachments', { data: { maxFileMb: null } })
  }
})

test('live: a skill changed elsewhere while edited keeps the draft and asks which version to go on with', async ({ page }) => {
  await skill(page, 'e2e-conflict', null, 'Conflict me', 'Original')
  const put = (body: string) => page.request.put('/api/skills/' + encodeURIComponent('user/e2e-conflict'), { data: { description: 'Conflict me', body } })
  await page.goto('/settings/skills?ui=new')
  await settings(page).getByRole('button', { name: /e2e-conflict/ }).click()
  await page.getByLabel('Instructions').fill('Mine')
  await put('Theirs')
  const notice = settings(page).getByRole('alert')
  await expect(notice).toContainText('This skill was changed elsewhere while you were editing')
  await expect(page.getByLabel('Instructions')).toHaveValue('Mine')
  await expect(settings(page).getByRole('button', { name: 'Save changes' })).toBeDisabled()

  await notice.getByRole('button', { name: 'Keep mine' }).click()
  await expect(notice).toHaveCount(0)
  await settings(page).getByRole('button', { name: 'Save changes' }).click()
  await expect(settings(page).getByRole('status')).toHaveText(/^Saved/)
  expect(await (await page.request.get('/api/skills/' + encodeURIComponent('user/e2e-conflict'))).json()).toMatchObject({ body: 'Mine' })

  await page.getByLabel('Instructions').fill('Mine again')
  await put('Theirs again')
  await notice.getByRole('button', { name: 'Load the saved one' }).click()
  await page.getByRole('dialog', { name: 'Load the saved skill?' }).getByRole('button', { name: 'Load the saved one' }).click()
  await expect(page.getByLabel('Instructions')).toHaveValue('Theirs again')
  await expect(notice).toHaveCount(0)
})

test('a skill saved elsewhere unseen by this page is refused by Seal, keeps the typed text and offers the three choices', async ({ page }) => {
  await skill(page, 'e2e-stale', null, 'Stale me', 'Original')
  const path = '/api/skills/' + encodeURIComponent('user/e2e-stale')
  await page.goto('/settings/skills?ui=new')
  await settings(page).getByRole('button', { name: /e2e-stale/ }).click()
  await page.getByLabel('Instructions').fill('Mine')
  // This page keeps the old list, so only Seal can tell the skill changed.
  const old = await (await page.request.get('/api/skills')).json()
  await page.route('**/api/skills', (route) => (route.request().method() === 'GET' ? route.fulfill({ json: old }) : route.fallback()))
  await page.request.put(path, { data: { description: 'Stale me', body: 'Theirs' } })

  await settings(page).getByRole('button', { name: 'Save changes' }).click()
  const notice = settings(page).getByRole('alert')
  await expect(notice).toContainText('This skill was changed elsewhere while you were editing')
  await expect(page.getByLabel('Instructions')).toHaveValue('Mine')
  expect(await (await page.request.get(path)).json()).toMatchObject({ body: 'Theirs' })
  await expect(notice.getByRole('button', { name: 'Keep mine' })).toBeVisible()
  await notice.getByRole('button', { name: 'Compare' }).click()
  await expect(notice.getByRole('group', { name: 'Your edits and the saved version' })).toContainText('Theirs')

  await notice.getByRole('button', { name: 'Load the saved one' }).click()
  await page.getByRole('dialog', { name: 'Load the saved skill?' }).getByRole('button', { name: 'Load the saved one' }).click()
  await expect(page.getByLabel('Instructions')).toHaveValue('Theirs')
  await expect(notice).toHaveCount(0)
})

test('live: a repository whose address changed elsewhere while edited asks which version to go on with', async ({ page }) => {
  await page.request.post('/api/repos', { data: { id: 'e2e-clash', url: 'https://github.com/acme/e2e-clash.git', vcs_kind: 'github', credential: { kind: 'pat', vault_key: 'seal-pat-e2e-clash' }, token: 'ghp_clash-example' } })
  await page.goto('/settings/repositories?ui=new')
  await settings(page).getByRole('button', { name: /e2e-clash/ }).click()
  await page.getByLabel('Owner').fill('mine')
  await page.request.put('/api/repos/e2e-clash', { data: { url: 'https://github.com/theirs/e2e-clash.git', vcs_kind: 'github', credential: { kind: 'pat', vault_key: 'seal-pat-e2e-clash' } } })
  const notice = settings(page).getByRole('alert')
  await expect(notice).toContainText('This repository was changed elsewhere while you were editing')
  await expect(page.getByLabel('Owner')).toHaveValue('mine')
  await expect(settings(page).getByRole('button', { name: 'Save changes' })).toBeDisabled()
  await notice.getByRole('button', { name: 'Load the newer version' }).click()
  await expect(page.getByLabel('Owner')).toHaveValue('theirs')
  await expect(notice).toHaveCount(0)
})

test('attachments: a lower limit set here refuses a larger file in the message box before any upload', async ({ page }) => {
  try {
    await page.goto('/settings/attachments?ui=new')
    const field = page.getByLabel('Largest file (MB)')
    await expect(field).toHaveValue('20')
    await field.fill('0')
    await expect(settings(page).getByRole('status')).toContainText('The largest file is a whole number of MB from 1 to')
    await expect(settings(page).getByRole('button', { name: 'Save changes' })).toBeDisabled()
    await field.fill('1')
    await expect(settings(page).getByText('Unsaved', { exact: true })).toBeVisible()
    await settings(page).getByRole('button', { name: 'Save changes' }).click()
    await expect(settings(page).getByRole('status')).toHaveText(/^Saved \d\d:\d\d$/)
    expect(await (await page.request.get('/api/settings/attachments')).json()).toMatchObject({ maxFileMb: 1 })

    const id = (await (await page.request.post('/api/sessions/new', { data: {} })).json()).session_id as string
    const uploads: string[] = []
    page.on('request', (r) => { if (r.url().includes('/api/sessions/') && r.url().includes('/attachments')) uploads.push(r.url()) })
    await page.goto(`/sessions/${id}?ui=new`)
    await page.locator('input[type=file][multiple]').setInputFiles({ name: 'big.bin', mimeType: 'application/octet-stream', buffer: Buffer.alloc(1024 * 1024 + 1) })
    await expect(page.locator('.composer')).toContainText('big.bin is larger than 1 MB, so it was not added.')
    expect(uploads).toEqual([])

    await page.goto('/settings/attachments?ui=new')
    await settings(page).getByRole('button', { name: 'Reset to default' }).first().click()
    await settings(page).getByRole('button', { name: 'Save changes' }).click()
    await expect(settings(page).getByRole('status')).toHaveText(/^Saved/)
    await expect(page.getByLabel('Largest file (MB)')).toHaveValue('20')
  } finally {
    await page.request.put('/api/settings/attachments', { data: { maxFileMb: null } })
  }
})

test('the theme chosen under Appearance applies at once in every tab and from the first paint', async ({ page }) => {
  const root = (p: Page) => p.locator('.seal-app')
  await page.emulateMedia({ colorScheme: 'light' })
  await page.goto('/settings/appearance?ui=new')
  const choices = settings(page).getByRole('radiogroup', { name: 'Theme' })
  await expect(choices.getByRole('radio', { name: /^System/ })).toBeChecked()
  const other = await page.context().newPage()
  await other.emulateMedia({ colorScheme: 'light' })
  await other.goto('/?ui=new')
  await expect(root(other)).toHaveClass(/seal-light/)

  await choices.getByRole('radio', { name: /^Dark/ }).check()
  await expect(root(page)).toHaveClass(/seal-dark/)
  await expect(root(other)).toHaveClass(/seal-dark/)

  // Before the app's code arrives, the empty page is already drawn dark.
  let release = () => {}
  const held = new Promise<void>((resolve) => { release = resolve })
  // The app's own code (main-*.js) waits; the small loader in front of it runs.
  await other.route('**/assets/main-*.js', async (route) => {
    await held
    await route.continue()
  })
  await other.reload({ waitUntil: 'domcontentloaded' })
  await expect.poll(() => other.evaluate(() => document.documentElement.style.colorScheme)).toBe('dark')
  await expect(root(other)).toHaveCount(0)
  release()
  await expect(root(other)).toHaveClass(/seal-dark/)

  await choices.getByRole('radio', { name: /^System/ }).check()
  await expect(root(page)).toHaveClass(/seal-light/)
  await expect(root(other)).toHaveClass(/seal-light/)
  await other.close()
})
