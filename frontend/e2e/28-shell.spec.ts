import type { Page, Route } from '@playwright/test'
import { chooseDetail, test, expect } from './fixtures'

/** A session with one turn sent, made through the API. */
async function sessionWithTurn(page: Page, message: string): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message } })).ok()).toBe(true)
  return id
}

/** Waits until the session's turn has written its reply. */
async function replied(page: Page, id: string): Promise<void> {
  await expect.poll(async () => {
    const entries = await (await page.request.get(`/api/sessions/${id}/transcript`)).json()
    return (entries as { direction: string }[]).some((e) => e.direction === 'response')
  }).toBe(true)
}

/** Answers the access status with `change` applied to the real one. */
async function statusAs(page: Page, change: (real: Record<string, unknown>) => Record<string, unknown>): Promise<void> {
  await page.route('**/api/auth/status', async (route: Route) => {
    const real = await (await route.fetch()).json() as Record<string, unknown>
    await route.fulfill({ json: change(real) })
  })
}

test('Sessions in the top bar leads back to the session that was open', async ({ page }) => {
  const title = `Come back ${Date.now()}`
  const id = await sessionWithTurn(page, title)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(title)
  const nav = page.getByRole('navigation', { name: 'Main' })
  await nav.getByRole('link', { name: 'Files' }).click()
  await expect(page).toHaveURL(/\/files/)
  await nav.getByRole('link', { name: 'Sessions' }).click()
  await expect(page).toHaveURL(new RegExp(`/sessions/${id}`))
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(title)
})

test('session rows show their whole title on hover, and the details on each row can be chosen and stay chosen', async ({ page }) => {
  const title = `A long title for a row that runs past the edge of the list ${Date.now()}`
  const id = await sessionWithTurn(page, title)
  await replied(page, id)
  await page.goto(`/sessions/${id}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  const row = rail.getByRole('link', { name: new RegExp(title) })
  await expect(row.locator('.srow-title')).toHaveAttribute('title', title)
  await expect(row.locator('.srow-sub')).toHaveText('Web')
  await rail.getByRole('button', { name: /^Row details/ }).click()
  const chooser = rail.getByRole('group', { name: 'Details on each row' })
  await chooser.getByRole('checkbox', { name: 'Provider' }).check()
  await chooser.getByRole('checkbox', { name: 'Agent' }).check()
  await chooser.getByRole('button', { name: 'Move Provider up' }).click()
  await expect(row.locator('.srow-sub')).toHaveText(/^Web · ollama/)
  await page.keyboard.press('Escape')
  await expect(chooser).toHaveCount(0)
  await page.reload()
  await expect(row.locator('.srow-sub')).toHaveText(/^Web · ollama/)
})

test('while live updates are down the session list says as of when, and catches up once they are back', async ({ page }) => {
  let down = true
  await page.routeWebSocket(() => true, (ws) => { if (down) ws.close(); else ws.connectToServer() })
  await page.goto('/?ui=new')
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  await expect(rail.getByText(/^Shown as of \d\d:\d\d\. Updates again once live updates are back\.$/)).toBeVisible()
  const title = `Made while offline ${Date.now()}`
  await replied(page, await sessionWithTurn(page, title))
  // Nothing is read on a timer meanwhile: the list keeps what it showed.
  await expect(rail.getByRole('link', { name: new RegExp(title) })).toHaveCount(0)
  down = false
  await expect(rail.getByRole('link', { name: new RegExp(title) })).toBeVisible({ timeout: 30_000 })
  await expect(rail.getByText(/^Shown as of/)).toHaveCount(0)
})

test('a session archived and restored after it was read shows no unread dot', async ({ page }) => {
  const stamp = Date.now()
  const a = await sessionWithTurn(page, `Restored ${stamp}`)
  const b = await sessionWithTurn(page, `Other ${stamp}`)
  await replied(page, a)
  await replied(page, b)
  await page.goto(`/sessions/${a}?ui=new`)
  // Production opens at position 1; this spec asserts fully-expanded shapes, so it sets the last position.
  await expect(page.getByRole('region', { name: 'Messages' })).not.toHaveAttribute('aria-busy', 'true')
  await chooseDetail(page, 3)
  await expect(page.getByRole('region', { name: 'Messages' }).getByRole('article')).toHaveCount(2)
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  const head = page.locator('.page-head')
  await head.getByRole('button', { name: 'Archive' }).click()
  await expect(page.getByText('This session is archived.')).toBeVisible()
  await rail.getByRole('link', { name: new RegExp(`Other ${stamp}`) }).click()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(`Other ${stamp}`)
  await rail.getByRole('button', { name: /Archived \(\d+\)/ }).click()
  await rail.getByRole('link', { name: new RegExp(`Restored ${stamp}`) }).click()
  await page.getByRole('button', { name: 'Restore session' }).click()
  await expect(page.getByText('This session is archived.')).toHaveCount(0)
  await rail.getByRole('link', { name: new RegExp(`Other ${stamp}`) }).click()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText(`Other ${stamp}`)
  const row = rail.getByRole('link', { name: new RegExp(`Restored ${stamp}`) })
  await expect(row.locator('[aria-label="Idle"]')).toBeVisible()
  await page.reload()
  await expect(row.locator('[aria-label="Idle"]')).toBeVisible()
})

test('while access control is off, every page warns about it and leads to the Access settings', async ({ page }) => {
  await statusAs(page, (s) => ({ ...s, state: 'open', authenticated: true }))
  await page.goto('/files?ui=new')
  const warning = page.getByRole('link', { name: /^Access control is off/ })
  await expect(warning).toBeVisible()
  await expect(page.getByRole('button', { name: 'Sign out' })).toHaveCount(0)
  await warning.click()
  await expect(page).toHaveURL(/\/settings\/access/)
  await expect(warning).toBeVisible()
})

test('Sign out sits in the top bar of every page and ends with the sign-in screen', async ({ page }) => {
  await page.goto('/machines?ui=new')
  await expect(page.getByRole('link', { name: /^Access control is off/ })).toHaveCount(0)
  // The worker's own sign-in stays: the sign-out request is answered here, and the status says signed out from then on.
  let out = false
  await page.route('**/api/auth/logout', (route) => { out = true; return route.fulfill({ json: {} }) })
  await statusAs(page, (s) => (out ? { ...s, authenticated: false } : s))
  await page.getByRole('button', { name: 'Sign out' }).click()
  await expect(page.getByRole('heading', { name: 'Sign in to Seal Harness' })).toBeVisible()
  expect(out).toBe(true)
})

test('the sign-in screen links the right address when the page was opened at another one', async ({ page }) => {
  await statusAs(page, (s) => ({ ...s, authenticated: false, origin: 'https://seal.example' }))
  await page.goto('/?ui=new')
  await expect(page.getByRole('heading', { name: 'Sign in to Seal Harness' })).toBeVisible()
  await expect(page.getByRole('link', { name: 'Open https://seal.example' })).toHaveAttribute('href', 'https://seal.example')
  await expect(page.getByText('seal access-control reset --yes')).toBeVisible()
})

test('an enrolment link can be pasted on the add-a-device screen', async ({ page }) => {
  await statusAs(page, (s) => ({ ...s, authenticated: false, enrollment_via: 'cli_token' }))
  await page.goto('/?ui=new')
  await page.getByRole('button', { name: 'Add this device with an enrolment link' }).click()
  await expect(page.getByRole('button', { name: 'Register a passkey' })).toBeDisabled()
  await page.getByLabel('Enrolment link or code').fill('http://localhost/#enroll=0123abcd')
  await page.getByRole('button', { name: 'Use it' }).click()
  await expect(page.getByText(/Enrolment link received/)).toBeVisible()
  await expect(page.getByRole('button', { name: 'Register a passkey' })).toBeEnabled()
})
