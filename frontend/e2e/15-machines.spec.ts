import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'

/** The machines list column of the Machines page. */
const list = (page: Page) => page.getByRole('main', { name: 'Machines' }).getByRole('region', { name: 'Machines' })
const row = (page: Page, name: string) => list(page).getByRole('button').filter({ hasText: name })

/** Machines stay in the worker's gateway, so each test removes its own; that also clears a default it set. */
const forget = (page: Page, name: string) => page.request.delete(`/api/machines/${name}`)

test('the Machines link in the top bar opens the machines page without the session list', async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 })
  await page.goto('/')
  const nav = page.getByRole('navigation', { name: 'Main' })
  await expect(nav.getByRole('link')).toHaveText(['Sessions', 'Files', 'Machines', 'Settings'])
  await nav.getByRole('link', { name: 'Machines' }).click()
  await expect(page).toHaveURL(/\/machines/)
  await expect(nav.locator('[aria-current=page]')).toHaveText('Machines')
  await expect(row(page, 'local')).toContainText('this machine')
  await expect(page.getByRole('navigation', { name: 'Sessions', exact: true })).toHaveCount(0)
})

test('Add shows the rules, and a machine is changed, made the default and deleted', async ({ page }) => {
  const name = `e2e-box-${Date.now()}`
  try {
    await page.goto('/machines')
    const other = await page.context().newPage()
    await other.goto('/machines')
    await expect(row(other, 'local')).toBeVisible()

    // The Add form applies Seal's rules before anything is sent. A machine can
    // only be added after a successful test, and this fixture has no reachable
    // sshd, so the walkthrough creates it over the API afterwards.
    await list(page).getByRole('button', { name: 'Add machine' }).click()
    const name$ = page.getByLabel('Name', { exact: true })
    const add = page.getByRole('main', { name: 'Machines' }).getByRole('button', { name: 'Add machine' }).last()
    await name$.fill('local')
    await expect(page.getByText('The name “local” is kept for Seal itself.')).toBeVisible()
    await expect(add).toBeDisabled()
    await name$.fill(name)
    await page.getByLabel('Host', { exact: true }).fill('box.example.invalid')
    await page.getByLabel('User', { exact: true }).fill('seal')
    await page.getByLabel('Port', { exact: true }).fill('70000')
    await page.getByLabel('Workspace', { exact: true }).fill('/srv/seal')
    await expect(page.getByText('A port is a whole number from 1 to 65535.')).toBeVisible()
    await expect(add).toBeDisabled()
    await page.getByLabel('Port', { exact: true }).fill('2222')
    // All three authentication tabs are offered.
    await expect(page.getByRole('tab', { name: 'Existing key' })).toBeVisible()
    await expect(page.getByRole('tab', { name: 'Make new key' })).toBeVisible()
    await expect(page.getByRole('tab', { name: 'Password' })).toBeVisible()
    await page.getByRole('button', { name: 'Cancel' }).click()

    const made = await page.request.post('/api/machines', {
      data: { name, host: 'box.example.invalid', user: 'seal', port: 2222, workspace: '/srv/seal' },
    })
    expect(made.status()).toBe(201)
    await page.reload()
    await expect(row(page, name)).toContainText('box.example.invalid · seal')
    await expect(row(other, name)).toContainText('box.example.invalid · seal')

    await row(page, name).click()
    await expect(page.getByRole('heading', { name })).toBeVisible()
    await expect(page.getByLabel('Port', { exact: true })).toHaveValue('2222')

    // A change to a field a connection depends on needs a test first. The
    // fixture cannot reach the host, so the save stays disabled until Revert.
    await page.getByLabel('User', { exact: true }).fill('builder')
    const save = page.getByRole('button', { name: 'Save changes' })
    await expect(save).toBeDisabled()
    await page.getByRole('button', { name: 'Test connection' }).click()
    await expect(page.getByText(/Not connected:/)).toBeVisible({ timeout: 60_000 })
    await expect(save).toBeDisabled()
    await page.getByRole('button', { name: 'Revert' }).click()
    await expect(page.getByLabel('User', { exact: true })).toHaveValue('seal')

    // A workspace-only change does not affect the connection, so it saves.
    await page.getByLabel('Workspace', { exact: true }).fill('/srv/seal2')
    await expect(save).toBeEnabled()
    await save.click()
    await expect(page.getByRole('status').filter({ hasText: 'Saved' })).toBeVisible()
    await page.reload()
    await row(page, name).click()
    await expect(page.getByLabel('Workspace', { exact: true })).toHaveValue('/srv/seal2')

    // The default.
    // Checked once Seal has made the change, so it is clicked, not checked.
    const useIt = page.getByRole('checkbox', { name: 'Use this machine for new sessions' })
    await useIt.click()
    await expect(useIt).toBeChecked()
    await expect(useIt).toBeDisabled()
    await expect(row(page, name)).toContainText('Default')
    await expect(row(other, name)).toContainText('Default')
    await expect(row(other, 'local')).not.toContainText('Default')

    // Delete, after the confirm.
    await page.getByRole('button', { name: 'Delete machine' }).click()
    const dialog = page.getByRole('dialog')
    await expect(dialog).toContainText('It is the default now. After deleting, new sessions run on local.')
    await dialog.getByRole('button', { name: 'Delete machine' }).click()
    await expect(row(page, name)).toHaveCount(0)
    await expect(row(other, name)).toHaveCount(0)
    const after = await (await page.request.get('/api/machines')).json() as { default: string | null }
    expect(after.default).toBeNull()
  } finally {
    await forget(page, name)
  }
})

test('Make new key mints ecdsa-sha2-nistp384, Copy works, and the promoted detail reports key_algorithm', async ({ page }) => {
  await page.context().grantPermissions(['clipboard-read', 'clipboard-write'])
  const name = `e2e-key-${Date.now()}`
  try {
    const made = await page.request.post('/api/machines', {
      data: { name, host: 'key.example.invalid', user: 'seal', workspace: '/srv/seal' },
    })
    expect(made.status()).toBe(201)
    await page.goto('/machines')
    await page.reload()
    await row(page, name).click()

    // The three tabs, one panel, the Existing key tab first.
    await expect(page.getByRole('tab', { name: 'Existing key' })).toHaveAttribute('aria-selected', 'true')
    await expect(page.getByLabel('Key file')).toBeVisible()
    await page.getByRole('tab', { name: 'Make new key' }).click()
    await expect(page.getByText('No key yet.')).toBeVisible()

    const responsePromise = page.waitForResponse(
      (r) => r.url().endsWith(`/api/machines/${name}/key`) && r.request().method() === 'POST',
    )
    await page.getByRole('button', { name: 'Create key' }).click()
    const response = await responsePromise
    expect(response.status()).toBe(201)
    const pending = await response.json() as { pending_key: string; public_key: string }
    await expect(page.getByLabel('Public key')).toHaveValue(/^ecdsa-sha2-nistp384 /)

    await page.getByRole('button', { name: 'Copy' }).click()
    await expect(page.getByRole('button', { name: 'Copied' })).toBeVisible()
    expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(pending.public_key)

    // With a pending key the Test affordance is enabled and invokable. The
    // fixture has no sshd, so it reports the failure; a real "connection
    // passes" is not claimed here.
    const testButton = page.getByRole('button', { name: 'Test connection' })
    await expect(testButton).toBeEnabled()
    await testButton.click()
    await expect(page.getByText(/Not connected:/)).toBeVisible({ timeout: 60_000 })

    // Promote over the API (the UI's Save is gated on the unreachable test):
    // the stored detail must report the algorithm and Seal-owned key.
    const promoted = await page.request.put(`/api/machines/${name}`, {
      data: { auth: 'generate', pending_key: pending.pending_key },
    })
    expect(promoted.status()).toBe(200)
    const detail = await (await page.request.get(`/api/machines/${name}`)).json() as {
      key: string | null; key_algorithm: string | null; key_seal_owned: boolean
    }
    expect(detail.key_algorithm).toBe('ecdsa-sha2-nistp384')
    expect(detail.key_seal_owned).toBe(true)
    expect(detail.key).toBeTruthy()

    // The Password tab renders its field; the fixture cannot complete a
    // password connection, so tab-level coverage is what e2e claims.
    await page.reload()
    await row(page, name).click()
    await page.getByRole('tab', { name: 'Password' }).click()
    await expect(page.locator('#mPassword')).toBeVisible()
  } finally {
    await forget(page, name)
  }
})

test('a new session offers the machines once there is a choice, and sends the one chosen', async ({ page }) => {
  const name = `e2e-run-${Date.now()}`
  const creates: Record<string, unknown>[] = []
  page.on('request', (r) => { if (r.method() === 'POST' && r.url().endsWith('/api/sessions/new')) creates.push(r.postDataJSON() as Record<string, unknown>) })
  try {
    await page.goto('/')
    await expect(page.getByRole('textbox', { name: 'First message to the agent' })).toBeVisible()
    await expect(page.getByRole('combobox', { name: 'Machine' })).toHaveCount(0)

    const made = await page.request.post('/api/machines', { data: { name, host: 'run.example.invalid', user: 'seal', workspace: '/srv/seal' } })
    expect(made.status()).toBe(201)
    // The page follows the change; Default sends no machine, so Seal's default decides.
    const picker = page.getByRole('combobox', { name: 'Machine' })
    await expect(picker).toBeVisible()
    await expect(picker.locator('option')).toHaveCount(3)
    await expect(picker.locator('option').first()).toHaveText('Default (local)')
    await expect(picker).toHaveValue('')
    await page.getByRole('textbox', { name: 'First message to the agent' }).fill(`On the default machine ${Date.now()}`)
    await page.getByRole('button', { name: 'Start session' }).click()
    await expect(page).toHaveURL(/\/sessions\/[^/?]+/, { timeout: 60_000 })
    expect(creates).toHaveLength(1)
    expect(creates[0]).not.toHaveProperty('machine')
    await expect(page.locator('.page-head h1 .clip')).toHaveAttribute('title', /on local$/)

    await page.goto('/')
    await page.getByRole('combobox', { name: 'Machine' }).selectOption(name)
    await page.getByRole('textbox', { name: 'First message to the agent' }).fill(`On the other machine ${Date.now()}`)
    await page.getByRole('button', { name: 'Start session' }).click()
    await expect(page).toHaveURL(/\/sessions\/[^/?]+/, { timeout: 60_000 })
    expect(creates).toHaveLength(2)
    expect(creates[1]).toMatchObject({ machine: name })
    await expect(page.locator('.page-head h1 .clip')).toHaveAttribute('title', new RegExp(`on ${name}$`))
    await expect(page.getByRole('navigation', { name: 'Sessions', exact: true })).toContainText(`on ${name}`)
  } finally {
    await forget(page, name)
  }
})
