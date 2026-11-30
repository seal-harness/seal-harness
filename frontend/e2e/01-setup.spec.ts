import { test, expect } from '@playwright/test'
import { addVirtualPasskey, authState, enrollmentToken } from './passkey'

/**
 * First-run setup in the new app, driven for real against the `seal serve`
 * instance started by `global-setup`.
 *
 * This spec runs **before** the others (Playwright orders files
 * alphabetically and `workers: 1` / `fullyParallel: false` serialise them), so
 * it is the spec that provisions the shared `SEAL_HOME`: the specs after it
 * find a configured vault and provider instead of setup.
 *
 * Dependencies: `age-keygen` and `age` on the gateway's PATH. Access control
 * is on, so the spec first registers a virtual passkey through the enrolment
 * link the gateway made, and saves the signed-in state for the specs after it.
 */

test('first-run setup — passkey, vault, then a local provider', async ({ page }) => {
  await addVirtualPasskey(page)

  // ── Protect this page: open the enrolment link, as the terminal prints it ──
  await page.goto(`/?ui=new#enroll=${await enrollmentToken()}`)
  await expect(page.getByRole('heading', { level: 1, name: 'Protect this page' })).toBeVisible({ timeout: 20_000 })
  // The token left the address at once.
  expect(new URL(page.url()).hash).toBe('')
  await page.getByRole('button', { name: 'Register a passkey' }).click()

  // ── Vault: local age key ──────────────────────────────────────────────
  await expect(page.getByRole('heading', { level: 1, name: 'Create your vault' })).toBeVisible({ timeout: 20_000 })
  await expect(page.getByRole('list', { name: 'Setup steps' })).toContainText('Passkey registered')
  await expect(page.getByRole('radio', { name: /local key/i })).toBeChecked()
  await page.getByRole('button', { name: 'Create vault' }).click()

  // ── Provider: Ollama, answered by the scripted stand-in ──────────────
  await expect(page.getByRole('heading', { level: 1, name: 'Choose a provider' })).toBeVisible({ timeout: 30_000 })
  await page.getByRole('radio', { name: /^ollama \(local\)/i }).check()
  await page.getByRole('button', { name: 'Continue with Ollama (local)' }).click()

  // ── Connect: no key for a local Ollama; save, make default, test ─────
  await expect(page.getByRole('heading', { level: 1, name: 'Connect Ollama (local)' })).toBeVisible()
  await page.getByRole('button', { name: 'Use Ollama (local) and test' }).click()
  await expect(page.getByText('Connected to Ollama (local)')).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Finish setup' }).click()

  // ── Done: the check list, then into the app without sending ──────────
  await expect(page.getByRole('heading', { level: 1, name: 'Seal Harness is ready' })).toBeVisible({ timeout: 20_000 })
  const check = page.getByRole('list', { name: 'Setup check' })
  await expect(check).toContainText('Passkey registered')
  // The stand-in lists only its own model, and none was chosen: no other model is named as ready.
  // Soft, so the signed-in state is still saved for the specs after this one.
  const model = check.getByRole('listitem').filter({ has: page.getByText('Model', { exact: true }) })
  await expect.soft(model).toContainText('None chosen')
  await expect.soft(model).not.toContainText('Ready')
  await expect.soft(check).not.toContainText('llama3.2')
  await page.getByRole('button', { name: 'Open Seal without sending' }).click()
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })
  await expect(page.getByRole('list', { name: 'Setup steps' })).toHaveCount(0)

  // A reload stays signed in and skips setup.
  await page.reload()
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })

  // The later specs start from today's app unless they ask for the new one,
  // so leave that choice remembered in the saved state.
  await page.goto('/?ui=old')
  await expect(page.getByText('Active Tabs').first()).toBeVisible({ timeout: 15_000 })
  await page.context().storageState({ path: authState() })
})
