import { mkdir, rm, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import { chooseDetail, test, expect } from './fixtures'
import { REPO_AGENT_TEXT, REPO_SKILL, serveGitRepo } from './gitRepo'

/** The repository with its own agent and skill, for every test of this file. */
let repo: Awaited<ReturnType<typeof serveGitRepo>>
test.beforeAll(async () => { repo = await serveGitRepo() })
test.afterAll(async () => { await repo.close() })

const message = (page: import('@playwright/test').Page) => page.getByRole('textbox', { name: 'First message to the agent' })

test('a session started with a repository clones it before the first message and uses its agent and skill', async ({ page }) => {
  await page.goto('/?ui=new')
  const text = `prompt-has: ${REPO_AGENT_TEXT} | ${REPO_SKILL} | seal-usage | ${Date.now()}`
  await message(page).fill(text)
  await page.getByRole('combobox', { name: 'Repository' }).fill(repo.url)
  await expect(page.getByRole('combobox', { name: 'Branch' })).toBeVisible()
  await page.getByRole('button', { name: 'Start session' }).click()
  await expect(page).toHaveURL(/\/sessions\/[^/?]+/, { timeout: 60_000 })
  const id = new URL(page.url()).pathname.split('/')[2]!

  const rows = page.getByRole('region', { name: 'Messages' }).getByRole('article')
  await expect(rows.filter({ hasText: 'Cloned into' })).toHaveCount(1)
  await expect(rows.filter({ hasText: 'Prompt has:' })).toContainText(`${REPO_AGENT_TEXT}=yes; ${REPO_SKILL}=yes; seal-usage=yes`)
  const texts = await rows.allTextContents()
  const cloned = texts.findIndex((t) => t.includes('Cloned into'))
  const asked = texts.findIndex((t) => t.includes('prompt-has:') && !t.includes('Prompt has:'))
  expect(cloned).toBeGreaterThanOrEqual(0)
  expect(cloned).toBeLessThan(asked)

  type Listed = { id: string; agent: string | null }
  const lists = await (await page.request.get('/api/lists')).json() as Record<'tabSessions' | 'recentSessions', Listed[]>
  expect([...lists.tabSessions, ...lists.recentSessions].find((s) => s.id === id)?.agent).toMatch(/agents-md$/)
})

test('a repository that cannot be cloned keeps the message; Send anyway sends it to the same session', async ({ page }) => {
  const creates: string[] = []
  page.on('request', (r) => { if (r.method() === 'POST' && r.url().endsWith('/api/sessions/new')) creates.push(r.url()) })
  await page.goto('/?ui=new')
  const text = `Clone this ${Date.now()}`
  await message(page).fill(text)
  // Refused here already, before any session is made.
  await page.getByRole('combobox', { name: 'Repository' }).fill('file:///tmp/repo')
  await expect(page.getByText('The address must start with https://')).toBeVisible()
  await expect(page.getByRole('button', { name: 'Start session' })).toBeDisabled()
  await page.getByRole('combobox', { name: 'Branch' }).fill('bad..branch')
  await page.getByRole('combobox', { name: 'Repository' }).fill('git://127.0.0.1:1/nothing-here')
  await expect(page.getByText("The branch can't contain two dots in a row.")).toBeVisible()
  await page.getByRole('combobox', { name: 'Branch' }).fill('')

  await page.getByRole('button', { name: 'Start session' }).click()
  const notice = page.getByRole('status').filter({ hasText: 'setting it up failed' })
  await expect(notice).toContainText("Seal couldn't set up git://127.0.0.1:1/nothing-here", { timeout: 60_000 })
  await expect(notice).toContainText('Your message is still here.')
  await expect(message(page)).toHaveValue(text)
  await expect(page).not.toHaveURL(/\/sessions\//)

  await notice.getByRole('button', { name: 'Send anyway' }).click()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(text)
  await expect(page.getByRole('region', { name: 'Messages' })).toContainText(new RegExp(`Received: (\\[web\\] )?${text}`))
  await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article').filter({ hasText: 'Clone failed' })).toHaveCount(1)
  expect(creates).toHaveLength(1)
})

test("a one-off agent file without Seal's front matter is the whole prompt", async ({ page }, info) => {
  const file = join(info.outputDir, 'one-off.md')
  await mkdir(info.outputDir, { recursive: true })
  await writeFile(file, 'You are the one-off reviewer.\n')
  await page.goto('/?ui=new')
  await message(page).fill(`prompt-has: You are the one-off reviewer. | seal-usage | ${Date.now()}`)
  await page.getByLabel('Agent file').setInputFiles(file)
  await expect(page.getByText('one-off.md')).toBeVisible()
  await expect(page.getByRole('combobox', { name: 'Agent' })).toBeDisabled()
  await page.getByRole('checkbox', { name: 'Add Seal Harness front matter' }).uncheck()
  await page.getByRole('button', { name: 'Start session' }).click()
  await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article').filter({ hasText: 'Prompt has:' }))
    .toContainText('You are the one-off reviewer.=yes; seal-usage=no')
})

/** Repositories set up in Settings for one test, the way the Settings page sends them, and removed after it. */
async function withRepos(page: import('@playwright/test').Page, repos: { id: string; url: string }[], body: () => Promise<void>) {
  for (const r of repos) {
    const res = await page.request.post('/api/repos', {
      data: { id: r.id, url: r.url, vcs_kind: 'github', credential: { kind: 'pat', vault_key: `seal-pat-${r.id}` }, token: 'e2e-example-token' },
    })
    expect(res.status(), await res.text()).toBe(201)
  }
  try {
    await body()
  } finally {
    for (const r of repos) await page.request.delete(`/api/repos/${r.id}`)
  }
}

test('a repository from Settings is picked by its name, cloned with its sign-in, and brings its agent; the others stay on offer', async ({ page, gateway }) => {
  // Settings takes repositories on GitHub's address form; this one is served here, and the clone is pointed at it.
  const mine = { id: `e2e-local-${Date.now().toString(36)}`, url: 'https://127.0.0.1/e2e/e2e-repo' }
  const cloneFrom = join(gateway.standIns, 'clone-from')
  await writeFile(cloneFrom, `https://127.0.0.1/e2e/ ${repo.url.replace(/e2e-repo$/, '')}\n`)
  const other = { id: `e2e-other-${Date.now().toString(36)}`, url: 'https://github.com/acme/e2e-other.git' }
  await withRepos(page, [mine, other], async () => {
    await page.goto('/?ui=new')
    await message(page).fill(`prompt-has: ${REPO_AGENT_TEXT} | ${Date.now()}`)
    const box = page.getByRole('combobox', { name: 'Repository' })
    await expect(box).toHaveAttribute('placeholder', 'No repository')
    await box.click()
    const list = page.getByRole('listbox', { name: 'Repositories' })
    await expect(list.getByRole('option', { name: 'No repository' })).toBeVisible()
    await expect(list.getByRole('option', { name: new RegExp(other.id) })).toContainText('github.com/acme/e2e-other')
    await list.getByRole('option', { name: new RegExp(mine.id) }).click()
    await expect(box).toHaveValue(mine.id)
    await expect(page.getByRole('combobox', { name: 'Branch' })).toBeVisible()

    const setUp = page.waitForRequest((r) => r.method() === 'POST' && r.url().endsWith('/setup-repo'))
    await page.getByRole('button', { name: 'Start session' }).click()
    expect((await setUp).postDataJSON()).toMatchObject({ url: mine.url })
    await expect(page).toHaveURL(/\/sessions\/[^/?]+/, { timeout: 60_000 })
    const id = new URL(page.url()).pathname.split('/')[2]!
    const rows = page.getByRole('region', { name: 'Messages' }).getByRole('article')
    await expect(rows.filter({ hasText: 'Cloned into' })).toHaveCount(1)
    await expect(rows.filter({ hasText: 'Prompt has:' })).toContainText(`${REPO_AGENT_TEXT}=yes`)
    type Listed = { id: string; agent: string | null }
    const lists = await (await page.request.get('/api/lists')).json() as Record<'tabSessions' | 'recentSessions', Listed[]>
    expect([...lists.tabSessions, ...lists.recentSessions].find((s) => s.id === id)?.agent).toMatch(/agents-md$/)

    // Next time it is chosen already, and every other choice is still offered.
    await page.goto('/?ui=new')
    await expect(box).toHaveValue(mine.id)
    await box.click()
    await expect(list.getByRole('option', { name: new RegExp(other.id) })).toBeVisible()
    await expect(list.getByRole('option', { name: new RegExp(mine.id) })).toHaveAttribute('aria-selected', 'true')
    await list.getByRole('option', { name: 'No repository' }).click()
    await expect(box).toHaveValue('')
    await expect(page.getByRole('combobox', { name: 'Agent' })).toBeVisible()
  })
  await rm(cloneFrom, { force: true })
})

test('with a repository the agents from Settings stay on offer, its own agent is the default; without one an agent file can be chosen too', async ({ page }, info) => {
  await page.goto('/?ui=new')
  const agent = page.getByRole('combobox', { name: 'Agent' })
  const frontMatter = page.getByRole('checkbox', { name: 'Add Seal Harness front matter' })
  await expect(agent).toBeVisible()
  await expect(page.getByRole('button', { name: 'Choose a file' })).toBeVisible()

  await page.getByRole('combobox', { name: 'Repository' }).fill(repo.url)
  await expect(agent).toBeEnabled()
  await expect(agent.locator('option:checked')).toHaveText(/^The repository's, else /)
  await expect(page.getByLabel('Agent file')).toHaveCount(0)
  await expect(page.getByRole('button', { name: 'Paste it' })).toHaveCount(0)
  await expect(page.getByText("Runs the repository's .agents/agents.md when it has one, unless you choose an agent here.")).toBeVisible()
  await expect(page.getByText('If it has none')).toHaveCount(0)
  // With a repository the checkbox says whose prompt it adds to.
  const repoGuidance = page.getByRole('checkbox', { name: "Add Seal's guidance to the repository's agent" })
  await expect(repoGuidance).toBeChecked()
  await expect(page.getByText("including the repository's own .agents/skills")).toBeVisible()
  await repoGuidance.uncheck()
  await expect(page.getByText("The repository's .agents/agents.md is the whole prompt")).toBeVisible()
  await repoGuidance.check()
  await expect(frontMatter).toHaveCount(0)

  // Taking the repository away brings the agent file back.
  await page.getByRole('combobox', { name: 'Repository' }).click()
  await page.getByRole('option', { name: 'No repository' }).click()
  await expect(agent).toBeVisible()
  await expect(page.getByRole('button', { name: 'Choose a file' })).toBeVisible()

  // A pasted definition is used like a file, front matter left out as asked.
  await page.getByRole('button', { name: 'Paste it' }).click()
  await page.getByRole('textbox', { name: 'Agent definition' }).fill('You are the pasted reviewer.')
  await page.getByRole('button', { name: 'Use this definition' }).click()
  await expect(page.getByText('Pasted definition')).toBeVisible()
  await expect(agent).toBeDisabled()
  await frontMatter.uncheck()
  await message(page).fill(`prompt-has: You are the pasted reviewer. | seal-usage | ${info.testId}`)
  await page.getByRole('button', { name: 'Start session' }).click()
  await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article').filter({ hasText: 'Prompt has:' }))
    .toContainText('You are the pasted reviewer.=yes; seal-usage=no')
})
