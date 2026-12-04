import type { Page } from '@playwright/test'
import { BRANCHES, REJECTED_TOKEN } from './fake-github'
import { test, expect } from './fixtures'

const message = (page: Page) => page.getByRole('textbox', { name: 'First message to the agent' })
const repoBox = (page: Page) => page.getByRole('combobox', { name: 'Repository' })
const branchBox = (page: Page) => page.getByRole('combobox', { name: 'Branch' })
const branchList = (page: Page) => page.getByRole('listbox', { name: 'Branches' })

type NewRepo = { id: string; url: string; credential: Record<string, string>; token?: string; generate_key?: boolean }

/** Repositories set up in Settings for one test, the way the Settings page sends them, and removed after it. */
async function withRepos(page: Page, repos: NewRepo[], body: () => Promise<void>) {
  for (const r of repos) {
    const res = await page.request.post('/api/repos', { data: { vcs_kind: 'github', ...r } })
    expect(res.status(), await res.text()).toBe(201)
  }
  try {
    await body()
  } finally {
    for (const r of repos) await page.request.delete(`/api/repos/${r.id}`)
  }
}

const tokenRepo = (id: string, token: string): NewRepo =>
  ({ id, url: `https://github.com/acme/${id}.git`, credential: { kind: 'pat', vault_key: `seal-pat-${id}` }, token })

/** Pick a repository from Settings by its name. */
async function pickRepo(page: Page, id: string) {
  await repoBox(page).click()
  await page.getByRole('listbox', { name: 'Repositories' }).getByRole('option', { name: new RegExp(id) }).click()
  await expect(repoBox(page)).toHaveValue(id)
}

test('a repository from Settings offers its branches, the default first; the one picked is cloned', async ({ page }) => {
  const id = `e2e-branchy-${Date.now().toString(36)}`
  const asked: string[] = []
  page.on('request', (r) => { if (r.url().includes('/branches')) asked.push(new URL(r.url()).pathname) })
  await withRepos(page, [tokenRepo(id, 'ghp_e2e-readable')], async () => {
    await page.goto('/?ui=new')
    await message(page).fill(`Work on the login branch ${Date.now()}`)
    await pickRepo(page, id)
    await expect(branchBox(page)).toHaveAttribute('placeholder', 'Default (main)')
    await branchBox(page).click()
    await expect(branchList(page).getByRole('option')).toHaveText(['Default (main)', ...BRANCHES])
    await branchList(page).getByRole('option', { name: 'feature/login' }).click()
    await expect(branchBox(page)).toHaveValue('feature/login')
    expect(asked).toEqual([`/api/repos/${id}/branches`])

    // The clone is not run here: the request that would start it is held back and read.
    let setUp: unknown = null
    await page.route('**/api/sessions/*/setup-repo', async (route) => { setUp = route.request().postDataJSON(); await route.abort() })
    await page.getByRole('button', { name: 'Start session' }).click()
    await expect(page.getByRole('status').filter({ hasText: 'setting it up failed' })).toBeVisible({ timeout: 30_000 })
    expect(setUp).toMatchObject({ url: `https://github.com/acme/${id}.git`, branch: 'feature/login' })
  })
})

test('when the branches cannot be listed the box says why in fixed words and still takes a typed name', async ({ page }) => {
  const id = `e2e-unlisted-${Date.now().toString(36)}`
  await withRepos(page, [tokenRepo(id, REJECTED_TOKEN)], async () => {
    await page.goto('/?ui=new')
    await message(page).fill(`Anything ${Date.now()}`)
    await pickRepo(page, id)
    await branchBox(page).click()
    await expect(branchList(page)).toContainText("Seal couldn't list the branches: GitHub rejected the token.")
    // What the host said is never shown.
    await expect(page.getByRole('main', { name: 'New session' })).not.toContainText('Invalid credentials')
    await expect(page.getByRole('main', { name: 'New session' })).not.toContainText(REJECTED_TOKEN)
    await branchBox(page).fill('release/2')
    await branchList(page).getByRole('option', { name: 'release/2' }).click()
    await expect(branchBox(page)).toHaveValue('release/2')
    await expect(page.getByRole('button', { name: 'Start session' })).toBeEnabled()
  })
})

test('a deploy-key repository or an address typed in asks for no branches', async ({ page }) => {
  const id = `e2e-keyed-${Date.now().toString(36)}`
  const asked: string[] = []
  page.on('request', (r) => { if (r.url().includes('/branches')) asked.push(r.url()) })
  await withRepos(page, [{ id, url: `git@github.com:acme/${id}.git`, credential: { kind: 'deploy_key', vault_key: `seal-deploy_key-${id}` }, generate_key: true }], async () => {
    await page.goto('/?ui=new')
    await pickRepo(page, id)
    await branchBox(page).click()
    await expect(branchList(page)).toContainText('Seal lists branches only for repositories that sign in with a token.')
    await expect(branchList(page).getByRole('option', { name: 'Default' })).toBeVisible()

    await repoBox(page).fill('git://127.0.0.1:1/typed-in')
    await branchBox(page).click()
    await expect(branchList(page).getByRole('option')).toHaveText(['Default'])
    expect(asked).toEqual([])
  })
})
