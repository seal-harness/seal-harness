import type { Page } from '@playwright/test'
import { FAKE_MODEL } from './fake-ollama'
import { chooseDetail, test, expect } from './fixtures'
import { REPO_AGENT_TEXT, serveGitRepo } from './gitRepo'

/** What a person chooses for a session is what it keeps: its agent, its agent file, its machine. */

let repo: Awaited<ReturnType<typeof serveGitRepo>>
/** A repository with no .agents of its own. */
let bare: Awaited<ReturnType<typeof serveGitRepo>>
test.beforeAll(async () => { repo = await serveGitRepo(); bare = await serveGitRepo({ agents: false }) })
test.afterAll(async () => { await repo.close(); await bare.close() })

type Listed = { id: string; agent: string | null; machine?: string | null; agentFile?: string | null }
async function listed(page: Page, id: string): Promise<Listed | undefined> {
  const lists = await (await page.request.get('/api/lists')).json() as Record<'tabSessions' | 'recentSessions', Listed[]>
  return [...lists.tabSessions, ...lists.recentSessions].find((s) => s.id === id)
}
const sessionId = (page: Page) => new URL(page.url()).pathname.split('/')[2]!
const message = (page: Page) => page.getByRole('textbox', { name: 'First message to the agent' })
const promptRow = (page: Page) => page.getByRole('region', { name: 'Messages' }).getByRole('article').filter({ hasText: 'Prompt has:' })

/** An agent of this worker's own, made for one test and removed after it. */
async function withAgent(page: Page, system: string, body: (id: string) => Promise<void>, opts: { asDefault?: boolean } = {}) {
  const id = `e2e-choice-${Date.now().toString(36)}`
  expect((await page.request.post('/api/agents', { data: { id, provider: 'ollama', model: FAKE_MODEL, system, tools: [] } })).ok()).toBe(true)
  if (opts.asDefault) expect((await page.request.put('/api/agents/default', { data: { agent: id } })).ok()).toBe(true)
  try {
    await body(id)
  } finally {
    if (opts.asDefault) await page.request.put('/api/agents/default', { data: { agent: null } })
    await page.request.delete(`/api/agents/${id}`)
  }
}

async function startWithRepo(page: Page, text: string, url = repo.url) {
  await message(page).fill(text)
  await page.getByRole('combobox', { name: 'Repository' }).fill(url)
  await expect(page.getByText("Runs the repository's .agents/agents.md when it has one, unless you choose an agent here.")).toBeVisible()
  // The agents from Settings stay on offer with a repository.
  await expect(page.getByRole('combobox', { name: 'Agent' })).toBeVisible()
  await page.getByRole('button', { name: 'Start session' }).click()
  await expect(page).toHaveURL(/\/sessions\/[^/?]+/, { timeout: 60_000 })
}

test('repository + an agent chosen from Settings: the chosen agent is used, not agents.md', async ({ page }) => {
  const chosen = 'You are the agent chosen for this session.'
  await withAgent(page, chosen, async (agent) => {
    await page.goto('/?ui=new')
    await page.getByRole('combobox', { name: 'Agent' }).selectOption(agent)
    await startWithRepo(page, `prompt-has: ${chosen} | ${REPO_AGENT_TEXT} | ${Date.now()}`)
    await expect(promptRow(page)).toContainText(`${chosen}=yes; ${REPO_AGENT_TEXT}=no`)
    expect((await listed(page, sessionId(page)))?.agent).toBe(agent)
  })
})

test('a repository without .agents still offers the agents from Settings, and the one chosen is used', async ({ page }) => {
  const chosen = 'You are the Settings agent for a bare repository.'
  await withAgent(page, chosen, async (agent) => {
    await page.goto('/?ui=new')
    await page.getByRole('combobox', { name: 'Repository' }).fill(bare.url)
    await expect(page.getByRole('combobox', { name: 'Branch' })).toBeVisible()
    const picker = page.getByRole('combobox', { name: 'Agent' })
    await expect(picker).toBeEnabled()
    await picker.selectOption(agent)
    await startWithRepo(page, `prompt-has: ${chosen} | ${Date.now()}`, bare.url)
    await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article').filter({ hasText: 'Cloned into' })).toHaveCount(1)
    await expect(promptRow(page)).toContainText(`${chosen}=yes`)
    expect((await listed(page, sessionId(page)))?.agent).toBe(agent)
  })
})

test('repository + nothing chosen uses agents.md', async ({ page }) => {
  const usual = 'You are the usual default agent.'
  await withAgent(page, usual, async () => {
    await page.goto('/?ui=new')
    await startWithRepo(page, `prompt-has: ${usual} | ${REPO_AGENT_TEXT} | ${Date.now()}`)
    await expect(promptRow(page)).toContainText(`${usual}=no; ${REPO_AGENT_TEXT}=yes`)
    expect((await listed(page, sessionId(page)))?.agent).toMatch(/agents-md$/)
  }, { asDefault: true })
})

test('repository + None: the session runs without an agent, not even the repository\'s', async ({ page }) => {
  const usual = 'You are the usual default agent.'
  await withAgent(page, usual, async () => {
    await page.goto('/?ui=new')
    await page.getByRole('combobox', { name: 'Agent' }).selectOption({ label: 'None' })
    await startWithRepo(page, `prompt-has: ${usual} | ${REPO_AGENT_TEXT} | ${Date.now()}`)
    await expect(promptRow(page)).toContainText(`${usual}=no; ${REPO_AGENT_TEXT}=no`)
    expect((await listed(page, sessionId(page)))?.agent ?? null).toBeNull()
  }, { asDefault: true })
})

test('an empty session that uses an agent file still shows the file after a reload', async ({ page }) => {
  const id = (await (await page.request.post('/api/sessions/new', { data: {} })).json()).session_id as string
  expect((await page.request.put(`/api/sessions/${id}/prompt`, { data: { prompt: 'You answer in one line.', name: 'drop.md' } })).ok()).toBe(true)
  for (const visit of ['open', 'reload']) {
    if (visit === 'open') await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
    else await page.reload()
    const setup = page.getByRole('region', { name: 'Session setup' })
    const picker = setup.getByRole('combobox', { name: 'Agent' })
    await expect(picker).toBeDisabled()
    await expect(picker.locator('option:checked')).toHaveText('The agent file')
    await expect(picker.locator('option', { hasText: 'drop.md' })).toHaveCount(0)
    await expect(setup.getByText('drop.md')).toBeVisible()
    await expect(setup.getByRole('button', { name: 'Remove' })).toBeVisible()
  }
  await page.getByRole('region', { name: 'Session setup' }).getByRole('button', { name: 'Remove' }).click()
  await expect.poll(async () => (await listed(page, id))?.agentFile).toBeNull()
  await expect(page.getByRole('region', { name: 'Session setup' }).getByRole('combobox', { name: 'Agent' })).toBeEnabled()
})

test('a session started on the default machine stays there when the default changes; its fork says where it runs', async ({ page }) => {
  const name = `e2e-stay-${Date.now()}`
  expect((await page.request.post('/api/machines', { data: { name, host: 'stay.example.invalid', user: 'seal', workspace: '/srv/seal' } })).status()).toBe(201)
  try {
    await page.goto('/?ui=new')
    const picker = page.getByRole('combobox', { name: 'Machine' })
    await expect(picker.locator('option').first()).toHaveText('Default (local)')
    await message(page).fill(`Stay here ${Date.now()}`)
    await page.getByRole('button', { name: 'Start session' }).click()
    await expect(page).toHaveURL(/\/sessions\/[^/?]+/, { timeout: 60_000 })
    const id = sessionId(page)
    expect((await listed(page, id))?.machine).toBe('local')

    expect((await page.request.put('/api/machines/default', { data: { name } })).ok()).toBe(true)
    await page.goto('/?ui=new')
    await expect(page.getByRole('combobox', { name: 'Machine' }).locator('option').first()).toHaveText(`Default (${name})`)
    expect((await listed(page, id))?.machine).toBe('local')

    await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
    const replies = page.getByRole('region', { name: 'Messages' }).getByRole('article')
    await expect(replies).toHaveCount(2)
    await replies.nth(1).getByRole('link', { name: 'Branch session from here' }).click()
    await expect(page.getByText('Runs on local, like the original.')).toBeVisible()
  } finally {
    await page.request.delete(`/api/machines/${name}`)
  }
})
