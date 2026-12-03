import type { Page, Route } from '@playwright/test'
import { test, expect } from './fixtures'

const settings = (page: Page) => page.getByRole('main', { name: 'Settings' })
const automation = (page: Page) => page.getByRole('main', { name: 'Automation' })

/** Requests to `prefix` that would change something: method, path and body. */
function sent(page: Page, prefix: string): string[] {
  const seen: string[] = []
  page.on('request', (r) => {
    const path = new URL(r.url()).pathname
    if (r.method() !== 'GET' && path.startsWith(prefix)) seen.push(`${r.method()} ${path} ${r.postData() ?? ''}`.trim())
  })
  return seen
}

test.describe('signed in', () => {
  test('access: a passkey shows its id, sign-ins and how it was added; the last one that works here cannot be removed', async ({ page }) => {
    await page.goto('/settings/access?ui=new')
    const list = settings(page).getByRole('region', { name: 'Passkeys' })
    const mine = list.getByRole('button').filter({ hasText: 'Works here' })
    await expect(mine).toHaveCount(1)
    const keys = (await (await page.request.get('/api/auth/credentials')).json()) as Array<{ id: string }>
    const id = keys[0]!.id
    await expect(mine).toContainText(id.slice(0, 8))
    await mine.click()
    await expect(settings(page)).toContainText(id)
    await expect(settings(page)).toContainText('Sign-ins')
    await expect(settings(page)).toContainText(/Added from the terminal|Added in an enrolment window|Added from another device|Confirmed with an existing passkey|Not recorded/)
    await expect(settings(page).getByRole('button', { name: 'Remove passkey' })).toBeDisabled()
    await expect(settings(page)).toContainText('This is the last passkey that signs in here')
  })

  test('access: a passkey for another address is removed after confirming', async ({ page }) => {
    const real = (await (await page.request.get('/api/auth/credentials')).json()) as unknown[]
    const other = { id: 'b0b0b0b0-other', label: 'old phone', created_at: '2026-01-02T10:00:00Z', sign_count: 7, rp_id: 'old.example', added_via: 'ui_token', current: false }
    let removed = false
    await page.route('**/api/auth/credentials', (route: Route) => route.request().method() === 'GET'
      ? route.fulfill({ status: 200, contentType: 'application/json', body: JSON.stringify(removed ? real : [...real, other]) })
      : route.continue())
    await page.route('**/api/auth/credentials/b0b0b0b0-other', (route: Route) => {
      if (route.request().method() !== 'DELETE') return route.continue()
      removed = true
      return route.fulfill({ status: 200, contentType: 'application/json', body: '{"ok":true,"removed":"b0b0b0b0-other"}' })
    })
    const changes = sent(page, '/api/auth/credentials')
    await page.goto('/settings/access?ui=new')
    const list = settings(page).getByRole('region', { name: 'Passkeys' })
    await list.getByRole('button', { name: /old phone/ }).click()
    await expect(settings(page)).toContainText('Added from another device')
    await settings(page).getByRole('button', { name: 'Remove passkey' }).click()
    const dialog = page.getByRole('dialog', { name: 'Remove old phone?' })
    await dialog.getByRole('button', { name: 'Cancel' }).click()
    expect(changes).toEqual([])
    await settings(page).getByRole('button', { name: 'Remove passkey' }).click()
    await dialog.getByRole('button', { name: 'Remove passkey' }).click()
    await expect(dialog).toHaveCount(0)
    await expect(list.getByRole('button', { name: /old phone/ })).toHaveCount(0)
    expect(changes).toEqual(['DELETE /api/auth/credentials/b0b0b0b0-other'])
  })

  test('schedules: provider, model and run-once are set in the form, stored, and the provider can be cleared again', async ({ page }) => {
    await page.goto('/automation/schedules?ui=new')
    await automation(page).getByRole('region', { name: 'Schedules' }).getByRole('button', { name: 'New schedule' }).click()
    await page.getByLabel('Name').fill('e2e-pinned')
    await page.getByLabel('Schedule', { exact: true }).fill('0 6 * * *')
    await page.getByLabel('Message to the agent').fill('Summarise the night.')
    await expect(page.getByLabel('Model')).toBeDisabled()
    await page.getByLabel('Provider').selectOption('ollama')
    await page.getByLabel('Model').fill('llama3.2')
    await page.getByLabel('Run once, then switch off').check()
    await automation(page).getByRole('button', { name: 'Create schedule' }).click()
    await expect(automation(page).getByRole('heading', { name: 'e2e-pinned' })).toBeVisible()
    const all = (await (await page.request.get('/api/cron')).json()) as Array<Record<string, unknown>>
    const made = all.find((j) => j.name === 'e2e-pinned')!
    expect(made).toMatchObject({ provider: 'ollama', model: 'llama3.2', one_shot: true })
    await expect(automation(page)).toContainText(String(made.id))

    await page.getByLabel('Provider').selectOption('')
    await expect(page.getByLabel('Model')).toHaveValue('')
    await automation(page).getByRole('button', { name: 'Save changes' }).click()
    await expect(automation(page).getByRole('status').filter({ hasText: /^Saved/ })).toBeVisible()
    const after = (await (await page.request.get(`/api/cron/${String(made.id)}`)).json()) as Record<string, unknown>
    expect(after.provider ?? null).toBeNull()
    expect(after.model ?? null).toBeNull()
  })

  test('schedules: a stored agent that no longer exists is kept and marked missing', async ({ page }) => {
    const made = await page.request.post('/api/cron', { data: { name: 'e2e-stale-agent', schedule: '0 3 * * *', prompt: 'x' } })
    const id = ((await made.json()) as { id: string }).id
    await page.route(`**/api/cron`, async (route: Route) => {
      if (route.request().method() !== 'GET') return route.continue()
      const res = await route.fetch()
      const body = ((await res.json()) as Array<Record<string, unknown>>).map((j) => (j.id === id ? { ...j, agent_def_id: 'gone-agent' } : j))
      return route.fulfill({ response: res, body: JSON.stringify(body) })
    })
    await page.goto('/automation/schedules?ui=new')
    await automation(page).getByRole('region', { name: 'Schedules' }).getByRole('button', { name: /e2e-stale-agent/ }).click()
    await expect(page.getByLabel('Agent', { exact: true })).toHaveValue('gone-agent')
    await expect(page.getByLabel('Agent', { exact: true }).locator('option:checked')).toHaveText('gone-agent (missing)')
  })

  test('channels: a Signal account and a sender can be given by UUID, and a new channel can set its length limit', async ({ page }) => {
    const changes = sent(page, '/api/channels')
    await page.goto('/automation/channels?ui=new')
    await automation(page).getByRole('region', { name: 'Channels' }).getByRole('button', { name: 'New channel' }).click()
    await automation(page).getByRole('radio', { name: 'Signal' }).check()
    await page.getByLabel('Label').fill('e2e uuid')
    await page.getByLabel('Signal account').fill('3f2504e0-4f89-41d3-9a0c-0305e82c3301')
    await page.getByLabel('Message length limit').fill('1500')
    await automation(page).getByRole('button', { name: 'Add person' }).click()
    const dialog = page.getByRole('dialog')
    await dialog.getByLabel('Phone number or Signal UUID').fill('uuid:9b2c1e4a-1111-4222-8333-444455556666')
    await expect(dialog).toContainText('Valid: uuid:9b2c1e4a-1111-4222-8333-444455556666')
    await dialog.getByRole('button', { name: 'Add person' }).click()
    await automation(page).getByRole('button', { name: 'Add channel' }).click()
    await expect(automation(page).getByRole('heading', { name: /Signal: e2e uuid/ })).toBeVisible()
    expect(changes).toHaveLength(1)
    const body = JSON.parse(changes[0]!.replace(/^POST \/api\/channels /, '')) as Record<string, unknown>
    expect(body).toMatchObject({ account: '3f2504e0-4f89-41d3-9a0c-0305e82c3301', text_chunk_limit: 1500, allow_from: ['uuid:9b2c1e4a-1111-4222-8333-444455556666'] })
  })
})
