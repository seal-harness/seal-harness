import type { Page } from '@playwright/test'
import { MISSING_OWNER, REJECTED_TOKEN } from './fake-github'
import { test, expect } from './fixtures'

const settings = (page: Page) => page.getByRole('main', { name: 'Settings' })

/** Fill in and send the Add repository form for a token repository. */
async function addTokenRepo(page: Page, owner: string, name: string, token: string) {
  await page.goto('/settings/repositories')
  const list = settings(page).getByRole('region', { name: 'Repositories' })
  await list.getByRole('button', { name: /Add (a )?repository/ }).first().click()
  await page.getByLabel('Owner').fill(owner)
  await page.getByLabel('Repository', { exact: true }).fill(name)
  await page.getByRole('radio', { name: /Personal Access Token/ }).check()
  await page.getByLabel('Access token', { exact: true }).fill(token)
  await settings(page).locator('.editor-actions').getByRole('button', { name: 'Add repository', exact: true }).click()
  return list.getByRole('button', { name: new RegExp(name) })
}

test('repository check: adding a token repository checks right away that Seal can read it', async ({ page }) => {
  const checks: string[] = []
  page.on('request', (r) => { if (r.url().endsWith('/check')) checks.push(new URL(r.url()).pathname) })
  const row = await addTokenRepo(page, 'acme', 'e2e-readable', 'ghp_e2e-readable')
  await expect(settings(page)).toContainText('Seal can read this repository')
  await expect(settings(page)).toContainText(/\d+ ms · over HTTPS/)
  await expect(row).toContainText('Can read')
  expect(checks).toEqual(['/api/repos/e2e-readable/check'])
})

test('repository check: a rejected token is stored anyway and says why in fixed words; Test access checks again', async ({ page }) => {
  const row = await addTokenRepo(page, 'acme', 'e2e-rejected', REJECTED_TOKEN)
  const editor = settings(page)
  await expect(editor).toContainText('Seal could not read this repository: GitHub rejected the token. It may have expired or been revoked. Type a new token and save it.')
  // What the host said is never shown.
  await expect(editor).not.toContainText('Invalid credentials')
  await expect(editor).not.toContainText(REJECTED_TOKEN)
  await expect(row).toContainText("Can't read")
  expect((await (await page.request.get('/api/repos/e2e-rejected')).json()).id).toBe('e2e-rejected')

  // Test access waits for a typed token to be saved.
  const testAccess = editor.getByRole('button', { name: 'Test access' })
  await page.getByLabel('New access token').fill('ghp_e2e-fixed')
  await expect(testAccess).toBeDisabled()
  await expect(editor).toContainText('Test access uses the saved token. Save the new token first.')
  // Saving the new token checks it again.
  await editor.getByRole('button', { name: 'Save changes' }).click()
  await expect(editor).toContainText('Seal can read this repository')
  await expect(row).toContainText('Can read')
  await expect(testAccess).toBeEnabled()
  await testAccess.click()
  await expect(editor).toContainText('Seal can read this repository')
})

test('repository check: a repository the token cannot see is reported with its owner and name', async ({ page }) => {
  await addTokenRepo(page, MISSING_OWNER, 'e2e-hidden', 'ghp_e2e-readable')
  await expect(settings(page)).toContainText(`GitHub shows no repository ${MISSING_OWNER}/e2e-hidden to this token.`)
})

test('repository check: a deploy key is not checked on Add and offers Test access on its key card', async ({ page }) => {
  const checks: string[] = []
  page.on('request', (r) => { if (r.url().endsWith('/check')) checks.push(r.url()) })
  await page.goto('/settings/repositories')
  const list = settings(page).getByRole('region', { name: 'Repositories' })
  await list.getByRole('button', { name: /Add (a )?repository/ }).first().click()
  await page.getByLabel('Owner').fill('acme')
  await page.getByLabel('Repository', { exact: true }).fill('e2e-keyed')
  await page.getByRole('radio', { name: /Deploy key/ }).check()
  await settings(page).locator('.editor-actions').getByRole('button', { name: 'Add repository', exact: true }).click()
  await expect(settings(page).getByLabel('Public key')).toBeVisible()
  await expect(settings(page)).toContainText('After adding the key on GitHub, press Test access.')
  await expect(settings(page).getByRole('button', { name: 'Test access' })).toBeEnabled()
  expect(checks).toEqual([])
})
