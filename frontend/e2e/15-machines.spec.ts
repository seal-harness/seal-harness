import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'

/** The machines list column of the Machines page. */
const list = (page: Page) => page.getByRole('main', { name: 'Machines' }).getByRole('region', { name: 'Machines' })
const row = (page: Page, name: string) => list(page).getByRole('button').filter({ hasText: name })

/** Machines stay in the worker's gateway, so each test removes its own; that also clears a default it set. */
const forget = (page: Page, name: string) => page.request.delete(`/api/machines/${name}`)

test('the Machines link in the top bar opens the machines page without the session list', async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 })
  await page.goto('/?ui=new')
  const nav = page.getByRole('navigation', { name: 'Main' })
  await expect(nav.getByRole('link')).toHaveText(['Sessions', 'Files', 'Machines', 'Settings'])
  await nav.getByRole('link', { name: 'Machines' }).click()
  await expect(page).toHaveURL(/\/machines/)
  await expect(nav.locator('[aria-current=page]')).toHaveText('Machines')
  await expect(row(page, 'local')).toContainText('this machine')
  await expect(page.getByRole('navigation', { name: 'Sessions', exact: true })).toHaveCount(0)
})

test('a machine is added, changed, made the default and deleted, and a second tab follows each change', async ({ page }) => {
  const name = `e2e-box-${Date.now()}`
  try {
    await page.goto('/machines?ui=new')
    const other = await page.context().newPage()
    await other.goto('/machines?ui=new')
    await expect(row(other, 'local')).toBeVisible()

    await list(page).getByRole('button', { name: 'Add machine' }).click()
    const name$ = page.getByLabel('Name', { exact: true })
    const add = page.getByRole('main', { name: 'Machines' }).getByRole('button', { name: 'Add machine' }).last()
    // The same rules Seal applies, before anything is sent.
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
    await add.click()

    await expect(row(page, name)).toContainText('box.example.invalid · seal')
    await expect(page.getByRole('heading', { name })).toBeVisible()
    await expect(page.getByLabel('Port', { exact: true })).toHaveValue('2222')
    await expect(row(other, name)).toContainText('box.example.invalid · seal')

    // A change, saved.
    await page.getByLabel('User', { exact: true }).fill('builder')
    await page.getByRole('button', { name: 'Save changes' }).click()
    await expect(page.getByRole('status').filter({ hasText: 'Saved' })).toBeVisible()
    await expect(row(page, name)).toContainText('box.example.invalid · builder')
    await expect(row(other, name)).toContainText('box.example.invalid · builder')

    // Seal's own refusal is shown and changes nothing.
    await page.getByLabel('Host', { exact: true }).fill('localhost')
    await page.getByRole('button', { name: 'Save changes' }).click()
    await expect(page.getByRole('alert')).toContainText('host "localhost" is this machine')
    await page.getByRole('button', { name: 'Revert' }).click()
    await expect(page.getByLabel('Host', { exact: true })).toHaveValue('box.example.invalid')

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

test('a new session offers the machines once there is a choice, and sends the one chosen', async ({ page }) => {
  const name = `e2e-run-${Date.now()}`
  const creates: Record<string, unknown>[] = []
  page.on('request', (r) => { if (r.method() === 'POST' && r.url().endsWith('/api/sessions/new')) creates.push(r.postDataJSON() as Record<string, unknown>) })
  try {
    await page.goto('/?ui=new')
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

    await page.goto('/?ui=new')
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
