import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'

const settings = (page: Page) => page.getByRole('main', { name: 'Settings' })

/** Records the method, path and body of each request under `prefix` that would change something. */
function sent(page: Page, prefix: string): string[] {
  const seen: string[] = []
  page.on('request', (r) => {
    const path = new URL(r.url()).pathname
    if (r.method() !== 'GET' && path.startsWith(prefix)) seen.push(`${r.method()} ${path} ${r.postData() ?? ''}`.trim())
  })
  return seen
}

test('providers: several model names typed at once become one model each', async ({ page }) => {
  await page.goto('/settings/providers?ui=new')
  await settings(page).getByRole('region', { name: 'Providers' }).getByRole('button', { name: /Ollama \(local\)/ }).click()
  const field = page.getByLabel('Model to add')
  await field.fill('e2e-m1, e2e-m2 e2e-m3')
  await field.press('Enter')
  const tags = settings(page).getByRole('group', { name: 'Models you use often' })
  for (const m of ['e2e-m1', 'e2e-m2', 'e2e-m3']) await expect(tags.getByRole('button', { name: `Remove ${m}` })).toBeVisible()
  await expect(tags).not.toContainText('e2e-m1, e2e-m2')
  // Nothing was saved; Revert drops the typed models.
  await settings(page).getByRole('button', { name: 'Revert' }).click()
  await expect(tags.getByRole('button', { name: 'Remove e2e-m1' })).toHaveCount(0)
})

test('repositories: changing only the bot account keeps the stored token', async ({ page }) => {
  await page.request.post('/api/repos', { data: { id: 'e2e-bot38', url: 'https://github.com/acme/e2e-bot38.git', vcs_kind: 'github', credential: { kind: 'machine_user', vault_key: 'seal-machine_user-e2e-bot38', username: 'old-bot' }, token: 'ghp_old-example' } })
  const changes = sent(page, '/api/repos')
  try {
    await page.goto('/settings/repositories?ui=new')
    await settings(page).getByRole('region', { name: 'Repositories' }).getByRole('button', { name: /e2e-bot38/ }).click()
    await settings(page).getByRole('button', { name: 'Change sign-in…' }).click()
    const dialog = page.getByRole('dialog')
    await dialog.getByRole('radio', { name: /Bot account/ }).check()
    await dialog.getByLabel('Bot account', { exact: true }).fill('new-bot')
    await expect(dialog).toContainText('Leave it empty to keep the token')
    await dialog.getByRole('button', { name: 'Change sign-in' }).click()
    await expect(dialog).toHaveCount(0)
    await expect(page.getByLabel('Bot account', { exact: true })).toHaveValue('new-bot')
    // The new sign-in is checked afterwards; that check is not a change.
    expect(changes.filter((c) => !c.includes('/check'))).toHaveLength(1)
    expect(changes[0]).not.toContain('token"')
    const secrets = (await (await page.request.get('/api/secrets')).json()) as unknown
    expect(JSON.stringify(secrets)).toContain('seal-machine_user-e2e-bot38')
  } finally {
    await page.request.delete('/api/repos/e2e-bot38')
  }
})

test('agents and skills: a group that is not a plain name is pointed out while typing', async ({ page }) => {
  await page.goto('/settings/agents?ui=new')
  await settings(page).getByRole('region', { name: 'Agents' }).getByRole('button', { name: 'New agent' }).click()
  const group = page.getByLabel('Group', { exact: true })
  await group.fill('my.team')
  await expect(group).toHaveAttribute('aria-invalid', 'true')
  await expect(settings(page)).toContainText('A group is a plain name')
  await group.fill('my-team')
  await expect(group).not.toHaveAttribute('aria-invalid')
  await settings(page).getByRole('button', { name: 'Cancel' }).click()

  await page.goto('/settings/skills?ui=new')
  await settings(page).getByRole('region', { name: 'Skills' }).getByRole('button', { name: 'New skill' }).click()
  const skillGroup = page.getByLabel('Group', { exact: true })
  await skillGroup.fill('-team')
  await expect(skillGroup).toHaveAttribute('aria-invalid', 'true')
  await expect(settings(page).getByRole('button', { name: 'Create skill' })).toBeDisabled()
})
