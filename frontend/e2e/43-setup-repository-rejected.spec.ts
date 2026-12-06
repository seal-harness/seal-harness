import { test, expect } from './fixtures'
import { REJECTED_TOKEN } from './fake-github'
import { fillRepository, setUpToRepository } from './setupToRepository'

/**
 * A token GitHub rejects is stored anyway, said in fixed words, and fixed in
 * place without adding the repository again. A file of its own: the gateway
 * fixture is worker-scoped and file-wide.
 */

test.use({ setUpGateway: false })

test('a rejected token says so in fixed words and is replaced in place', async ({ page }) => {
  await setUpToRepository(page)

  await fillRepository(page, 'acme', 'e2e-rejected', REJECTED_TOKEN)
  await page.getByRole('button', { name: 'Add repository', exact: true }).click()

  // The fixed sentence, never what GitHub said, and never the token.
  await expect(page.getByText(/GitHub rejected the token/)).toBeVisible({ timeout: 20_000 })
  await expect(page.getByText(/Invalid credentials/)).toHaveCount(0)
  await expect(page.locator('body')).not.toContainText(REJECTED_TOKEN)
  // The repository was registered: Seal reports the failure on the row it made.
  await page.getByRole('button', { name: 'Not now', exact: true }).click()
  await expect(page.getByRole('list', { name: 'Setup check' })).toContainText('Set up.')

  // Going back fixes it in place, under the same vault key.
  await page.getByRole('button', { name: 'Go back to Add a repository' }).click()
  await page.getByLabel('New access token').fill('ghp_e2e-fixed')
  await page.getByRole('button', { name: 'Replace the token' }).click()
  await expect(page.getByText('Seal can read this repository')).toBeVisible({ timeout: 20_000 })

  // One repository, one secret: replacing changed the value, not the entry.
  const repos = (await (await page.request.get('/api/repos')).json()) as { id: string; credential: { vault_key: string } }[]
  expect(repos).toHaveLength(1)
  expect(repos[0]?.credential.vault_key).toBe('github-pat')
})
