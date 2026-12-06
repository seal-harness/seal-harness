import { test, expect } from './fixtures'
import { fillRepository, setUpToRepository } from './setupToRepository'

/**
 * The optional repository step, for real: a named token and one repository,
 * against the gateway's own stand-in for github.com.
 *
 * A file of its own because the gateway fixture is worker-scoped and
 * file-wide; a second test here would reuse a wizard the first finished.
 */

test.use({ setUpGateway: false })

test('a first run adds a repository with a named token, and Seal can read it', async ({ page }) => {
  await setUpToRepository(page)

  // The token name is the reusable handle, and the default is the plain one.
  await expect(page.getByLabel('Token name')).toHaveValue('github-pat')
  await fillRepository(page, 'acme', 'e2e-readable', 'ghp_e2e-readable')
  await page.getByRole('button', { name: 'Add repository', exact: true }).click()

  // Seal stored the token and asked github.com whether it can read it.
  await expect(page.getByText('Seal can read this repository')).toBeVisible({ timeout: 20_000 })
  await expect(page.getByText(/\d+ ms · over HTTPS/)).toBeVisible()
  // The typed token is gone from the page.
  await expect(page.getByLabel('Access token')).toHaveCount(0)

  // The token really reached the vault under the typed name, which is what
  // lets a later repository reuse it instead of pasting it again.
  const names = (await (await page.request.get('/api/secrets')).json()) as string[]
  expect(names).toContain('github-pat')

  await page.getByRole('button', { name: 'Continue', exact: true }).click()
  const check = page.getByRole('list', { name: 'Setup check' })
  await expect(check).toContainText('Set up.')
  await page.getByRole('button', { name: 'Open Seal without sending' }).click()
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })

  // A reload stays in the app: setup is complete with the repository registered.
  await page.reload()
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })
})
