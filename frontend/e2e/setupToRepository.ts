import { expect, type Page } from '@playwright/test'
import { addVirtualPasskey, enrollmentToken } from './passkey'

/**
 * Walk a fresh gateway's wizard up to the optional repository step: a passkey,
 * a local vault, and a local Ollama (answered by the scripted stand-in).
 *
 * Every spec that needs the repository page starts here rather than repeating
 * the four clicks, and each of those specs must be a file of its own: the
 * gateway fixture is worker-scoped and file-wide, so a second test in one file
 * would find a gateway whose wizard the first already finished.
 */
export async function setUpToRepository(page: Page): Promise<void> {
  await addVirtualPasskey(page)

  await page.goto(`/?ui=new#enroll=${await enrollmentToken()}`)
  await expect(page.getByRole('heading', { level: 1, name: 'Protect this page' })).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Register a passkey' }).click()

  await expect(page.getByRole('heading', { level: 1, name: 'Create your vault' })).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Create vault' }).click()

  await expect(page.getByRole('heading', { level: 1, name: 'Choose a provider' })).toBeVisible({ timeout: 30_000 })
  await page.getByRole('radio', { name: /^ollama \(local\)/i }).check()
  await page.getByRole('button', { name: 'Continue with Ollama (local)' }).click()

  await expect(page.getByRole('heading', { level: 1, name: 'Connect Ollama (local)' })).toBeVisible()
  await page.getByRole('button', { name: 'Use Ollama (local) and test' }).click()
  await expect(page.getByText('Connected to Ollama (local)')).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Finish setup' }).click()

  await expect(page.getByRole('heading', { level: 1, name: 'Add a repository' })).toBeVisible({ timeout: 20_000 })
}

/** Fill the Add form. The token name defaults to `github-pat`; a spec that
 *  needs another name types it. */
export async function fillRepository(page: Page, owner: string, name: string, token: string): Promise<void> {
  await page.getByLabel('Owner').fill(owner)
  await page.getByLabel('Repository', { exact: true }).fill(name)
  await page.getByLabel('Access token').fill(token)
}
