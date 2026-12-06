import { test, expect } from './fixtures'
import { MISSING_OWNER } from './fake-github'
import { fillRepository, setUpToRepository } from './setupToRepository'

/**
 * A repository the token cannot see is reported with its owner and name, so
 * the person can check on GitHub rather than guess. A file of its own: the
 * gateway fixture is worker-scoped and file-wide.
 */

test.use({ setUpGateway: false })

test('a repository the token cannot see is named in the sentence', async ({ page }) => {
  await setUpToRepository(page)

  await fillRepository(page, MISSING_OWNER, 'e2e-hidden', 'ghp_e2e-readable')
  await page.getByRole('button', { name: 'Add repository', exact: true }).click()

  // The owner and repository are the actionable part.
  await expect(page.getByText(new RegExp(`GitHub shows no repository ${MISSING_OWNER}/e2e-hidden`))).toBeVisible({ timeout: 20_000 })
  // The step is optional, so leaving is offered even though it failed.
  await expect(page.getByRole('button', { name: /Continue anyway/ })).toBeEnabled()
})
