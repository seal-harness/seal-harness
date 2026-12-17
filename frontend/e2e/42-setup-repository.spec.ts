import { test, expect } from './fixtures'
import { MISSING_OWNER, REJECTED_TOKEN } from './fake-github'
import { fillRepository, setUpToRepository } from './setupToRepository'

/**
 * The optional repository step, for real, against the gateway's own stand-in
 * for github.com.
 *
 * **All three cases walk one setup**, in one file, on purpose. The enrolment
 * token a fresh gateway writes is single-use — `reapTokenFile` deletes it the
 * moment it is claimed (`Seal/Security/EnrollmentGrant.hs:663`) — and
 * `setUpGateway` is worker-scoped, so only the first setup spec to land on a
 * worker can enrol. Three files would each pass alone and fail two-in-three
 * when a run put them together. One file, one worker, one token, one walk.
 *
 * The three cases are the requirements' Done-when 1/3 (the happy path, and the
 * typed token name reaching the vault so another repository can reuse it),
 * Done-when 4 (a rejected token said in fixed words, then replaced in place)
 * and Done-when 5 (a repository the token cannot see, named with its owner).
 */

test.use({ setUpGateway: false })

test('a first run adds a repository, survives a rejected token, and names one it cannot see', async ({ page }) => {
  await setUpToRepository(page)

  // ── Done-when 4: a token GitHub rejects ────────────────────────────────
  // The repository is registered anyway; the failure is said in fixed words,
  // never in GitHub's, and never with the token on the page.
  await fillRepository(page, 'acme', 'e2e-rejected', REJECTED_TOKEN)
  await page.getByRole('button', { name: 'Add repository', exact: true }).click()
  await expect(page.getByText(/GitHub rejected the token/)).toBeVisible({ timeout: 20_000 })
  await expect(page.getByText(/Invalid credentials/)).toHaveCount(0)
  await expect(page.locator('body')).not.toContainText(REJECTED_TOKEN)

  // Fixed in place, under the same vault key: no second repository, no second
  // secret, so whatever else used that name follows the new token.
  await page.getByLabel('New access token').fill('ghp_e2e-fixed')
  await page.getByRole('button', { name: 'Replace the token' }).click()
  await expect(page.getByText('Seal can read this repository')).toBeVisible({ timeout: 20_000 })

  const afterReplace = (await (await page.request.get('/api/repos')).json()) as { id: string; credential: { vault_key: string } }[]
  expect(afterReplace).toHaveLength(1)
  expect(afterReplace[0]?.credential.vault_key).toBe('github-pat')

  // ── Done-when 1 and 3: a second repository, reusing that token ─────────
  // The wizard may end with none, one or several repositories, so a second is
  // added from here rather than from the completion page.
  await page.getByRole('button', { name: 'Add another repository' }).click()
  await expect(page.getByLabel('Token name')).toHaveValue('github-pat')
  await fillRepository(page, 'acme', 'e2e-readable', 'ghp_e2e-readable')
  await page.getByRole('button', { name: 'Add repository', exact: true }).click()
  await expect(page.getByText('Seal can read this repository')).toBeVisible({ timeout: 20_000 })
  await expect(page.getByText(/\d+ ms · over HTTPS/)).toBeVisible()

  // Two repositories, both readable.
  const both = (await (await page.request.get('/api/repos')).json()) as { id: string }[]
  expect(both.map((r) => r.id).sort()).toEqual(['e2e-readable', 'e2e-rejected'])

  // ── Done-when 5: a repository the token cannot see ─────────────────────
  // Named with its owner and repository, so the person checks on GitHub rather
  // than guessing. Not now leaves it registered and unfixed, which the step
  // allows: it is optional.
  await page.getByRole('button', { name: 'Add another repository' }).click()
  await fillRepository(page, MISSING_OWNER, 'e2e-hidden', 'ghp_e2e-readable')
  await page.getByRole('button', { name: 'Add repository', exact: true }).click()
  await expect(page.getByText(new RegExp(`GitHub shows no repository ${MISSING_OWNER}/e2e-hidden`))).toBeVisible({ timeout: 20_000 })
  await expect(page.getByRole('button', { name: /Continue anyway/ })).toBeEnabled()

  // The typed name is the vault entry, so a later repository can point at it.
  const names = (await (await page.request.get('/api/secrets')).json()) as string[]
  expect(names).toContain('github-pat')

  // ── The completion page, then into the app ─────────────────────────────
  // The last repository could not be read, so leaving knowingly is offered
  // instead of a plain Continue.
  await page.getByRole('button', { name: /Continue anyway/ }).click()
  // The machine step is the last optional one; Not now reaches the completion page.
  await expect(page.getByRole('heading', { level: 1, name: 'Add a machine' })).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Not now' }).click()
  const check = page.getByRole('list', { name: 'Setup check' })
  await expect(check).toContainText('Set up.')
  await page.getByRole('button', { name: 'Open Seal without sending' }).click()
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })

  // A reload stays in the app: setup is complete with both repositories.
  await page.reload()
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })
})
