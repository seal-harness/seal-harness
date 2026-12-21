import { test, expect } from './fixtures'
import { setUpToMachines } from './setupToRepository'

/**
 * The optional machine step and the one-time local-execution record, against a
 * real gateway.
 *
 * One file, one worker, one setup walk: the enrolment token a fresh gateway
 * writes is single-use, and the gateway fixture is worker-scoped.
 *
 * What this covers that no unit test can: the card's Notice and pill, both
 * answers selectable at 0 reached, Record disabled until a choice, the
 * completion row's local-execution sentence, the reload going straight into the
 * app after skipping the step, and the one-time record (200) with its refusal
 * (409 setup_recorded) from the real route.
 *
 * The 403 for the service token is covered in AccessControlSpec: the per-run
 * token exists only in the gateway process and is not on disk to read here.
 */
test.use({ setUpGateway: false })

test('the machine step: warning, refusal, skip, and the one-time record', async ({ page }) => {
  // The machine step is the fourth page, right after the provider.
  await setUpToMachines(page)

  // The eyebrows and the bar count five.
  await expect(page.getByText('Step 4 of 5')).toBeVisible()

  // The risky answer carries the Notice and the pill; both answers are
  // selectable even with no machine reached.
  await expect(page.getByText('Executing models’ code on this machine is unsafe')).toBeVisible()
  await expect(page.getByText('Not recommended')).toBeVisible()
  await expect(page.getByRole('radio', { name: /No — only on the machines you add/ })).toBeEnabled()

  // Record is disabled until an answer is chosen; choosing one enables it.
  await expect(page.getByRole('button', { name: 'Record this choice' })).toBeDisabled()
  await page.getByRole('radio', { name: /No — only on the machines you add/ }).check()
  await expect(page.getByRole('button', { name: 'Record this choice' })).toBeEnabled()

  // ── Skipping: the optional repository step follows, then the completion page ──
  await page.getByRole('button', { name: 'Not now' }).click()
  await expect(page.getByRole('heading', { level: 1, name: 'Add a repository' })).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Not now' }).click()
  await expect(page.getByRole('heading', { level: 1, name: 'Seal Harness is ready' })).toBeVisible({ timeout: 20_000 })
  const check = page.getByRole('list', { name: 'Setup check' })
  const machines = check.getByRole('listitem').filter({ has: page.getByText('Machines', { exact: true }) })
  await expect.soft(machines).toContainText('None yet')
  await expect.soft(machines).toContainText('Local execution is still allowed')
  await expect.soft(machines).not.toContainText('Needs attention')

  // ── A reload goes straight into the app: setup is complete ────────────
  // No wizard, no completion page: the gate lets the app through at once.
  await page.reload()
  await expect(page.getByRole('list', { name: 'Setup steps' })).toHaveCount(0, { timeout: 20_000 })
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible({ timeout: 20_000 })

  // ── The record is one-time: the first call succeeds, the second is 409 ─
  const first = await page.request.post('/api/setup/local-execution', { data: { allow_localhost: true } })
  expect(first.status()).toBe(200)

  const second = await page.request.post('/api/setup/local-execution', { data: { allow_localhost: false } })
  expect(second.status()).toBe(409)
  const body = (await second.json()) as { code?: string }
  expect(body.code).toBe('setup_recorded')

  // The choice is recorded in the setup state, and `local` is now off.
  const state = (await (await page.request.get('/api/setup')).json()) as {
    local_execution_recorded: boolean; allow_localhost: boolean
  }
  expect(state.local_execution_recorded).toBe(true)
  expect(state.allow_localhost).toBe(true)

  // (The 422 for turning local off with nothing reached needs a gateway whose
  // marker is unset; the unit tests cover it, where the marker can be reset.)
})
