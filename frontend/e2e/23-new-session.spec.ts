import type { Page } from '@playwright/test'
import { FAKE_MODEL } from './fake-ollama'
import { chooseModel, test, expect } from './fixtures'

type Listed = { id: string; agent: string | null; model: string; runtime: string; sealFrontMatter?: boolean }

async function listed(page: Page, id: string): Promise<Listed | undefined> {
  const lists = await (await page.request.get('/api/lists')).json() as Record<'tabSessions' | 'recentSessions', Listed[]>
  return [...lists.tabSessions, ...lists.recentSessions].find((s) => s.id === id)
}

const sessionId = (page: Page) => new URL(page.url()).pathname.split('/')[2]!
const message = (page: Page) => page.getByRole('textbox', { name: 'First message to the agent' })
const modelBox = (page: Page) => page.getByRole('combobox', { name: 'Model' })

test('the model box takes a name Seal does not list, remembers it, and brings the choice back next time', async ({ page }) => {
  const typed = `gemma4:e2e-${Date.now().toString(36)}`
  await page.goto('/?ui=new')
  await modelBox(page).focus()
  // The list names the provider of each model, the default provider and Ollama's state.
  await expect(page.getByRole('listbox')).toContainText(/ollama \(default\) \(Ready · \d+ Models?\)/)
  await expect(page.getByRole('option', { name: new RegExp(`^${FAKE_MODEL.replace('.', '\\.')} · ollama`) })).toBeVisible()
  await expect(modelBox(page)).toHaveAttribute('placeholder', /^Default/)
  await modelBox(page).fill(typed)
  await expect(page.getByRole('option', { name: `${typed} · ollama`, exact: true })).toBeVisible()
  await modelBox(page).press('Enter')
  await expect(modelBox(page)).toHaveValue(`${typed} · ollama`)
  await message(page).fill(`Typed model ${Date.now()}`)
  await page.getByRole('button', { name: 'Start session' }).click()
  await expect(page).toHaveURL(/\/sessions\/[^/?]+/)
  expect(await listed(page, sessionId(page))).toMatchObject({ model: typed, runtime: 'session:ollama' })

  await page.goto('/?ui=new')
  await expect(modelBox(page)).toHaveValue(`${typed} · ollama`)
  await modelBox(page).fill('')
  await modelBox(page).press('Enter')
  await expect(modelBox(page)).toHaveValue('')
  await modelBox(page).press('ArrowDown')
  await expect(page.getByRole('listbox')).toContainText('Typed before')
  await expect(page.getByRole('option', { name: `${typed} · ollama`, exact: true })).toBeVisible()
  await modelBox(page).press('Escape')
  await expect(page.getByRole('listbox')).toHaveCount(0)
})

test('a listed model is picked by keyboard', async ({ page }) => {
  await page.goto('/?ui=new')
  await modelBox(page).focus()
  await modelBox(page).press('ArrowDown')
  await modelBox(page).press('ArrowDown')
  await modelBox(page).press('Enter')
  await expect(modelBox(page)).toHaveValue(`${FAKE_MODEL} · ollama`)
  await chooseModel(page, 'ollama', FAKE_MODEL)
  await expect(modelBox(page)).toHaveValue(`${FAKE_MODEL} · ollama`)
})

test('with a default agent, None starts a session without any agent; agents added elsewhere show up at once', async ({ page }) => {
  const agent = `e2e-none-${Date.now().toString(36)}`
  const later = `${agent}-later`
  expect((await page.request.post('/api/agents', { data: { id: agent, provider: 'ollama', model: FAKE_MODEL, system: 'Default.', tools: [] } })).ok()).toBe(true)
  expect((await page.request.put('/api/agents/default', { data: { agent } })).ok()).toBe(true)
  try {
    await page.goto('/?ui=new')
    const picker = page.getByRole('combobox', { name: 'Agent' })
    await expect(picker.locator('option:checked')).toHaveText(`Default (${agent})`)
    await page.request.post('/api/agents', { data: { id: later, provider: 'ollama', model: FAKE_MODEL, system: 'Later.', tools: [] } })
    await expect(picker.locator('option', { hasText: later })).toHaveCount(1)
    await picker.selectOption({ label: 'None' })
    await message(page).fill(`No agent ${Date.now()}`)
    await page.getByRole('button', { name: 'Start session' }).click()
    await expect(page).toHaveURL(/\/sessions\/[^/?]+/)
    await expect.poll(async () => (await listed(page, sessionId(page)))?.agent).toBeNull()
  } finally {
    await page.request.put('/api/agents/default', { data: { agent: null } })
    await page.request.delete(`/api/agents/${agent}`)
    await page.request.delete(`/api/agents/${later}`)
  }
})

test('a session with no messages yet can still change its agent and front matter on its own page', async ({ page }) => {
  const agent = `e2e-empty-${Date.now().toString(36)}`
  expect((await page.request.post('/api/agents', { data: { id: agent, provider: 'ollama', model: FAKE_MODEL, system: 'Empty.', tools: [] } })).ok()).toBe(true)
  try {
    const id = (await (await page.request.post('/api/sessions/new', { data: {} })).json()).session_id as string
    await page.goto(`/sessions/${id}?ui=new`)
    const setup = page.getByRole('region', { name: 'Session setup' })
    await expect(setup).toContainText('No messages yet.')
    await setup.getByRole('combobox', { name: 'Agent' }).selectOption(agent)
    await expect.poll(async () => (await listed(page, id))?.agent).toBe(agent)
    await setup.getByRole('checkbox', { name: 'Add Seal Harness front matter' }).uncheck()
    await expect.poll(async () => (await listed(page, id))?.sealFrontMatter).toBe(false)
    await setup.getByRole('combobox', { name: 'Agent' }).selectOption({ label: 'None' })
    await expect.poll(async () => (await listed(page, id))?.agent).toBeNull()
    await setup.getByLabel('Agent file').setInputFiles({ name: 'one-off.md', mimeType: 'text/markdown', buffer: Buffer.from('You answer in one line.') })
    await expect(setup).toContainText('one-off.md')
    await expect(setup.getByRole('combobox', { name: 'Agent' })).toBeDisabled()

    await page.getByRole('textbox', { name: /^Message to/ }).fill(`First ${Date.now()}`)
    await page.getByRole('button', { name: 'Send', exact: true }).click()
    await expect(page.getByRole('region', { name: 'Session setup' })).toHaveCount(0)
  } finally {
    await page.request.delete(`/api/agents/${agent}`)
  }
})
