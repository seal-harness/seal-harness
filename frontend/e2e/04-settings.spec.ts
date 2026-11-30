import { test, expect, type Page } from '@playwright/test'
import { authState } from './passkey'

test.use({ storageState: async ({}, use) => use(authState()) })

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

test('an agent opens read only, and opening it writes nothing', async ({ page }) => {
  await page.request.post('/api/agents', { data: { id: 'e2e-notes', provider: 'ollama', model: 'gemma4:12b', system: 'You write release notes.', tools: ['FILE_READ', 'SKILL_LOAD'] } })
  const changes = writes(page)
  await page.goto('/settings/agents?ui=new')
  await settings(page).getByRole('button', { name: /e2e-notes/ }).click()
  const head = settings(page).getByRole('heading', { name: 'e2e-notes' })
  await expect(head).toBeVisible()
  await expect(page.getByLabel('Instructions')).toHaveValue('You write release notes.')
  await expect(page.getByLabel('Instructions')).not.toBeEditable()
  await expect(page.getByRole('list', { name: 'Allowed tools' }).getByRole('listitem')).toHaveText(['FILE_READ', 'SKILL_LOAD'])
  await expect(settings(page).getByRole('button', { name: /Save|Delete/ })).toHaveCount(0)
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
  await expect(page.getByLabel('Name')).toHaveValue('user/e2e-release/changelog-entry')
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

test('Delete asks first, names the other skills Seal deletes with it, and Cancel sends nothing', async ({ page }) => {
  await skill(page, 'e2e-del-a/twin', 'e2e-del-a', 'First twin')
  await skill(page, 'e2e-del-b/twin', 'e2e-del-b', 'Second twin')
  const changes = writes(page)
  await page.goto('/settings/skills?ui=new')
  const list = settings(page).getByRole('region', { name: 'Skills' })
  await list.getByRole('button', { name: /First twin/ }).click()
  await settings(page).getByRole('button', { name: 'Delete skill' }).click()
  const dialog = page.getByRole('dialog', { name: 'Delete twin?' })
  await expect(dialog).toContainText('user/e2e-del-b/twin')
  await dialog.getByRole('button', { name: 'Cancel' }).click()
  await expect(dialog).toHaveCount(0)
  expect(changes).toEqual([])
  await settings(page).getByRole('button', { name: 'Delete skill' }).click()
  await dialog.getByRole('button', { name: 'Delete skill' }).click()
  await expect(dialog).toHaveCount(0)
  await expect(list.getByRole('button', { name: /twin/ })).toHaveCount(0)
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
  expect(await page.evaluate(() => JSON.stringify({ ...sessionStorage }))).not.toContain('example-value')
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
