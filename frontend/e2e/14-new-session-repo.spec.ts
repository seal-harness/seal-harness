import { mkdir, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import { test, expect } from './fixtures'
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
  await page.getByLabel('Repository').fill(repo.url)
  await expect(page.getByLabel('Branch')).toBeVisible()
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
  await page.getByLabel('Repository').fill('file:///tmp/repo')
  await expect(page.getByText('The address must start with https://')).toBeVisible()
  await expect(page.getByRole('button', { name: 'Start session' })).toBeDisabled()
  await page.getByLabel('Branch').fill('bad..branch')
  await page.getByLabel('Repository').fill('git://127.0.0.1:1/nothing-here')
  await expect(page.getByText("The branch can't contain two dots in a row.")).toBeVisible()
  await page.getByLabel('Branch').fill('')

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
