import type { Route } from '@playwright/test'
import { test, expect } from './fixtures'
import { addVirtualPasskey, enrollmentToken } from './passkey'

// A fresh, unconfigured gateway in a worker of its own (fixtures.ts).
test.use({ setUpGateway: false })

test('a stopped Ollama can be skipped, or given another address; finished steps open again from the rail', async ({ page }) => {
  await addVirtualPasskey(page)
  // Seal reports Ollama as not running, as on a machine without it.
  await page.route('**/api/setup', async (route: Route) => {
    if (route.request().method() !== 'GET') return route.continue()
    const res = await route.fetch()
    const body = (await res.json()) as { providers: Array<Record<string, unknown>> }
    body.providers = body.providers.map((p) => (p.id === 'ollama' ? { ...p, readiness: 'not-running' } : p))
    return route.fulfill({ response: res, body: JSON.stringify(body) })
  })
  await page.goto(`/?ui=new#enroll=${await enrollmentToken()}`)
  await page.getByRole('button', { name: 'Register a passkey' }).click({ timeout: 20_000 })
  await page.getByRole('radio', { name: /YubiKey/i }).check({ timeout: 20_000 })
  await expect(page.getByLabel('Require a touch')).toBeChecked()
  await expect(page.getByLabel('Require the PIN')).toBeChecked()
  // My own key: the how-to is shown, and a refused recipient is marked at that field.
  await page.getByRole('radio', { name: /My own age key/i }).check()
  await expect(page.getByText('age-keygen -o ~/.config/age/keys.txt')).toBeVisible()
  await page.getByLabel('Recipient (public key)').fill('not-a-key')
  await page.getByLabel('Identity file path').fill('/nowhere/keys.txt')
  await page.getByRole('button', { name: 'Create vault' }).click()
  await expect(page.getByLabel('Recipient (public key)')).toHaveAttribute('aria-invalid', 'true')
  await expect(page.getByLabel('Recipient (public key)')).toHaveAccessibleDescription(/Seal refused this recipient/)
  await page.getByRole('radio', { name: /local key/i }).check()
  await page.getByRole('button', { name: 'Create vault' }).click()
  await page.getByRole('radio', { name: /^ollama \(local\)/i }).check({ timeout: 30_000 })
  await expect(page.getByRole('button', { name: 'Continue with Ollama (local)' })).toBeDisabled()

  await page.getByRole('button', { name: 'Use Ollama on another machine' }).click()
  await expect(page.getByRole('heading', { level: 1, name: 'Connect Ollama (local)' })).toBeVisible()
  await expect(page.getByLabel('Address (optional)')).toBeVisible()
  await page.getByRole('button', { name: 'Go back to Choose a provider' }).click()
  await expect(page.getByRole('heading', { level: 1, name: 'Choose a provider' })).toBeVisible()

  await page.getByRole('button', { name: 'Continue without a working provider' }).click()
  await page.getByRole('button', { name: 'Open Seal' }).click()
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })
  // The choice is kept by Seal: the chosen provider is the default, and a reload goes straight in.
  const setup = (await (await page.request.get('/api/setup')).json()) as { required_complete: boolean }
  expect(setup.required_complete).toBe(true)
  await page.reload()
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })
  await expect(page.getByRole('heading', { level: 1, name: 'Choose a provider' })).toHaveCount(0)
})
