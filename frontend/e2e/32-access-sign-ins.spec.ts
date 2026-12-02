import { execFile } from 'node:child_process'
import { promisify } from 'node:util'
import type { Page, Route } from '@playwright/test'
import { test, expect } from './fixtures'
import { addVirtualPasskey } from './passkey'

const settings = (page: Page) => page.getByRole('main', { name: 'Settings' })

/** A one-time enrolment token from the terminal command, as an owner would make one. */
async function terminalToken(home: string): Promise<string> {
  const { stdout } = await promisify(execFile)(process.env.SEAL_BIN!, ['access-control', 'enroll', '--force'], { env: { ...process.env, SEAL_HOME: home } })
  const token = stdout.split('\n')[0]?.trim()
  if (!token) throw new Error('seal access-control enroll printed no token')
  return token
}

const ids = async (page: Page) => ((await (await page.request.get('/api/auth/credentials')).json()) as Array<{ id: string }>).map((k) => k.id)

test('removing a passkey ends the sign-in of each browser that used it; this browser stays signed in', async ({ page, browser, gateway }) => {
  const before = await ids(page)
  // A second browser adds its own passkey through a link from the terminal and is signed in with it.
  const other = await browser.newContext({ baseURL: gateway.url })
  try {
    const second = await other.newPage()
    await addVirtualPasskey(second)
    await second.goto(`/?ui=new#enroll=${await terminalToken(gateway.home)}`)
    await second.getByRole('button', { name: 'Register a passkey' }).click({ timeout: 20_000 })
    await expect(second.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 15_000 })
    expect((await second.request.get('/api/sessions')).status()).toBe(200)
    const added = (await ids(page)).find((id) => !before.includes(id))!

    await page.goto('/settings/access?ui=new')
    await settings(page).getByRole('region', { name: 'Passkeys' }).getByRole('button').filter({ hasText: added.slice(0, 8) }).click()
    await settings(page).getByRole('button', { name: 'Remove passkey' }).click()
    await page.getByRole('dialog').getByRole('button', { name: 'Remove passkey' }).click()
    await expect(page.getByRole('dialog')).toHaveCount(0)
    expect(await ids(page)).toEqual(before)

    expect((await second.request.get('/api/sessions')).status()).toBe(401)
    await second.reload()
    await expect(second.getByRole('heading', { name: 'Sign in to Seal Harness' })).toBeVisible()
    expect((await page.request.get('/api/sessions')).status()).toBe(200)
  } finally {
    await other.close()
  }
})

test('while access control is off, a passkey offers no sign-out and the status page says Access is Off', async ({ page }) => {
  await page.route('**/api/auth/status', async (route: Route) => {
    const real = await (await route.fetch()).json() as Record<string, unknown>
    await route.fulfill({ json: { ...real, state: 'open', authenticated: true } })
  })
  await page.route('**/api/health/checks', async (route: Route) => {
    const real = await (await route.fetch()).json() as { checks: Array<Record<string, unknown>> }
    real.checks = real.checks.map((c) => (c.id === 'access' ? { ...c, status: 'ok', code: 'access_open', data: {} } : c))
    await route.fulfill({ json: real })
  })
  await page.goto('/settings/access?ui=new')
  await settings(page).getByRole('region', { name: 'Passkeys' }).getByRole('button').filter({ hasText: 'Works here' }).first().click()
  await expect(settings(page).getByRole('button', { name: 'Remove passkey' })).toBeVisible()
  await expect(settings(page).getByText('Sign out of this browser')).toHaveCount(0)

  await page.goto('/health?ui=new')
  const access = page.getByRole('main', { name: 'System health' }).getByLabel('Access', { exact: true })
  await expect(access).toContainText('Off')
  await expect(access).toContainText('Access control is off')
  await expect(access).not.toContainText('Working')
  // A health frame can make the page ask again as the test ends.
  await page.unrouteAll({ behavior: 'ignoreErrors' })
})
