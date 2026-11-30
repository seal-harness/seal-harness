import { test, expect, type Page } from '@playwright/test'
import { authState } from './passkey'

test.use({ storageState: async ({}, use) => use(authState()) })

const automation = (page: Page) => page.getByRole('main', { name: 'Automation' })

test('the automation menu opens schedules and channels by their address', async ({ page }) => {
  await page.goto('/automation?ui=new')
  const menu = page.getByRole('navigation', { name: 'Automation' })
  await expect(menu.locator('[aria-current=page]')).toHaveText('Schedules')
  await menu.getByRole('link', { name: 'Channels' }).click()
  await expect(page).toHaveURL(/\/automation\/channels/)
  await expect(menu.locator('[aria-current=page]')).toHaveText('Channels')
  await page.goto('/cron?ui=new')
  await expect(page).toHaveURL(/\/automation\/schedules/)
  await expect(automation(page)).toBeVisible()
})

/** Records every request to the automation routes that would change something. */
function writes(page: Page): string[] {
  const seen: string[] = []
  page.on('request', (r) => {
    if (r.method() !== 'GET' && /\/api\/(cron|channels)/.test(r.url())) seen.push(`${r.method()} ${new URL(r.url()).pathname}`)
  })
  return seen
}

/** A schedule made through the API; returns its id. */
async function schedule(page: Page, name: string, extra: Record<string, unknown> = {}): Promise<string> {
  const made = await page.request.post('/api/cron', { data: { name, schedule: '0 3 * * *', prompt: 'Check the dependencies for new releases.', ...extra } })
  expect(made.ok()).toBe(true)
  return ((await made.json()) as { id: string }).id
}

test('schedules are listed in plain words, open with their figures, and a failed load never looks empty', async ({ page }) => {
  await schedule(page, 'e2e-nightly', { enabled: true, timezone: 'Europe/Berlin' })
  await schedule(page, 'e2e-weekly', { schedule: '0 8 * * 1' })
  const changes = writes(page)
  await page.goto('/automation/schedules?ui=new')
  const list = automation(page).getByRole('region', { name: 'Schedules' })
  await expect(list.getByRole('button', { name: /e2e-nightly/ })).toContainText('On')
  await expect(list.getByRole('button', { name: /e2e-nightly/ })).toContainText('Every day at 03:00')
  await expect(list.getByRole('button', { name: /e2e-weekly/ })).toContainText('Off')
  await expect(list.getByRole('button', { name: /e2e-weekly/ })).toContainText('Every Monday at 08:00')
  await list.getByRole('button', { name: /e2e-nightly/ }).click()
  await expect(automation(page).getByRole('heading', { name: 'e2e-nightly' })).toBeVisible()
  await expect(page.getByLabel('Message to the agent')).toHaveValue('Check the dependencies for new releases.')
  await expect(automation(page)).toContainText('Runs every day at 03:00, Europe/Berlin.')
  await expect(automation(page)).toContainText(/Next run(Today|Tomorrow) \d\d:\d\d/)

  let fail = true
  await page.route('**/api/cron', (route) => (fail ? route.fulfill({ status: 500, contentType: 'application/json', body: '{"error":"boom"}' }) : route.continue()))
  await page.reload()
  await expect(list).toContainText('List not loaded')
  await expect(list.getByRole('button')).toHaveCount(0)
  const card = automation(page).getByRole('alert')
  await expect(card).toContainText('Could not load your schedules')
  fail = false
  await card.getByRole('button', { name: 'Try again' }).click()
  await expect(list.getByRole('button', { name: /e2e-nightly/ })).toBeVisible()
  expect(changes).toEqual([])
})

test('an edit is kept after reloading, Save stores only what changed, and the gateway has it', async ({ page }) => {
  const id = await schedule(page, 'e2e-edit', { timezone: 'Europe/Berlin' })
  const bodies: string[] = []
  page.on('request', (r) => { if (r.method() === 'PUT' && r.url().includes('/api/cron/')) bodies.push(r.postData() ?? '') })
  await page.goto('/automation/schedules?ui=new')
  const list = automation(page).getByRole('region', { name: 'Schedules' })
  await list.getByRole('button', { name: /e2e-edit/ }).click()
  await page.getByLabel('Schedule', { exact: true }).fill('30 8 * * 1-5')
  await expect(automation(page)).toContainText('Runs every weekday at 08:30, Europe/Berlin.')
  await expect(list.getByRole('button', { name: /e2e-edit/ })).toContainText('Unsaved')
  await page.reload()
  await expect(page.getByLabel('Schedule', { exact: true })).toHaveValue('30 8 * * 1-5')
  expect(bodies).toEqual([])
  await automation(page).getByRole('button', { name: 'Save changes' }).click()
  await expect(automation(page).getByRole('status')).toHaveText(/^Saved \d\d:\d\d$/)
  await expect(list.getByRole('button', { name: /e2e-edit/ })).toContainText('Every weekday at 08:30')
  expect(bodies).toEqual(['{"schedule":"30 8 * * 1-5"}'])
  const stored = await (await page.request.get(`/api/cron/${id}`)).json()
  expect(stored).toMatchObject({ schedule: '30 8 * * 1-5', timezone: 'Europe/Berlin', name: 'e2e-edit' })
})

test('a schedule with a mistake says so beside the field, Save stays off, and Revert drops the edit', async ({ page }) => {
  await schedule(page, 'e2e-invalid')
  const changes = writes(page)
  await page.goto('/automation/schedules?ui=new')
  await automation(page).getByRole('region', { name: 'Schedules' }).getByRole('button', { name: /e2e-invalid/ }).click()
  const field = page.getByLabel('Schedule', { exact: true })
  await field.fill('0 25 * * *')
  await expect(field).toHaveAttribute('aria-invalid', 'true')
  await expect(field).toHaveAccessibleDescription('Hour must be between 0 and 23. The second part is the hour, and it is 25.')
  const save = automation(page).getByRole('button', { name: 'Save changes' })
  await expect(save).toBeDisabled()
  await expect(automation(page).getByRole('status')).toHaveText('Not saved. Fix the schedule first.')
  await page.getByLabel('Message to the agent').fill('/queue resume')
  await expect(page.getByLabel('Message to the agent')).toHaveAccessibleDescription(/can't start with \//)
  await automation(page).getByRole('button', { name: 'Revert' }).click()
  await expect(field).toHaveValue('0 3 * * *')
  await expect(field).not.toHaveAttribute('aria-invalid')
  expect(changes).toEqual([])
})

test('a save the gateway refuses shows its reason and keeps the edit', async ({ page }) => {
  await schedule(page, 'e2e-refused')
  await page.goto('/automation/schedules?ui=new')
  await automation(page).getByRole('region', { name: 'Schedules' }).getByRole('button', { name: /e2e-refused/ }).click()
  await page.getByLabel('Name').fill('e2e-refused-renamed')
  await page.route('**/api/cron/*', (route) => (route.request().method() === 'PUT'
    ? route.fulfill({ status: 400, contentType: 'application/json', body: '{"error":"name must be 1-100 characters"}' })
    : route.continue()))
  await automation(page).getByRole('button', { name: 'Save changes' }).click()
  const card = automation(page).getByRole('alert')
  await expect(card).toContainText('Your changes were not saved')
  await expect(card).toContainText('name must be 1-100 characters')
  await expect(page.getByLabel('Name')).toHaveValue('e2e-refused-renamed')
})

test('Enabled switches the saved schedule at once and leaves unsaved edits alone', async ({ page }) => {
  const id = await schedule(page, 'e2e-switch')
  const bodies: string[] = []
  page.on('request', (r) => { if (r.method() === 'PUT' && r.url().includes('/api/cron/')) bodies.push(r.postData() ?? '') })
  await page.goto('/automation/schedules?ui=new')
  const list = automation(page).getByRole('region', { name: 'Schedules' })
  await list.getByRole('button', { name: /e2e-switch/ }).click()
  await page.getByLabel('Name').fill('e2e-switch-draft')
  await expect(page.getByLabel('Enabled')).toHaveAccessibleDescription(/unsaved edits are not saved/)
  await page.getByLabel('Enabled').click()
  await expect(page.getByLabel('Enabled')).toBeChecked()
  await expect(list.getByRole('button', { name: /e2e-switch/ })).toContainText('On')
  expect(bodies).toEqual(['{"enabled":true}'])
  await expect(page.getByLabel('Name')).toHaveValue('e2e-switch-draft')
  expect(await (await page.request.get(`/api/cron/${id}`)).json()).toMatchObject({ enabled: true, name: 'e2e-switch' })
  await page.getByLabel('Enabled').click()
  await expect(page.getByLabel('Enabled')).not.toBeChecked()
  await expect(list.getByRole('button', { name: /e2e-switch/ })).toContainText('Off')
  expect(bodies).toEqual(['{"enabled":true}', '{"enabled":false}'])
})

test('a new schedule is created only by Create schedule, is kept after reloading, and opens once made', async ({ page }) => {
  const changes = writes(page)
  await page.goto('/automation/schedules?ui=new')
  const list = automation(page).getByRole('region', { name: 'Schedules' })
  await list.getByRole('button', { name: 'New schedule' }).click()
  await expect(list.getByRole('button', { name: /New schedule.*Not created/ })).toBeVisible()
  const create = automation(page).getByRole('button', { name: 'Create schedule' })
  await expect(create).toBeDisabled()
  await expect(automation(page).getByRole('status')).toHaveText('Add a name, schedule and message.')
  await page.getByLabel('Name').fill('e2e-created')
  await page.getByLabel('Schedule', { exact: true }).fill('0 7 * * 1')
  await page.getByLabel('Time zone').selectOption('Europe/London')
  await page.getByLabel('Message to the agent').fill('Write the weekly summary.')
  await page.reload()
  await expect(page.getByLabel('Message to the agent')).toHaveValue('Write the weekly summary.')
  await expect(page.getByLabel('Time zone')).toHaveValue('Europe/London')
  expect(changes).toEqual([])
  await create.click()
  await expect(automation(page).getByRole('heading', { name: 'e2e-created' })).toBeVisible()
  await expect(list.getByRole('button', { name: /e2e-created/ })).toContainText('Every Monday at 07:00')
  await expect(list.getByRole('button', { name: /e2e-created/ })).toContainText('Off')
  expect(changes).toEqual(['POST /api/cron'])
  const all = (await (await page.request.get('/api/cron')).json()) as { name: string; timezone: string | null }[]
  expect(all.find((s) => s.name === 'e2e-created')).toMatchObject({ timezone: 'Europe/London' })
})

test('Delete asks first, Cancel sends nothing, and only the chosen schedule goes', async ({ page }) => {
  const doomed = await schedule(page, 'e2e-doomed')
  await schedule(page, 'e2e-kept')
  const changes = writes(page)
  await page.goto('/automation/schedules?ui=new')
  const list = automation(page).getByRole('region', { name: 'Schedules' })
  await list.getByRole('button', { name: /e2e-doomed/ }).click()
  await automation(page).getByRole('button', { name: 'Delete schedule' }).click()
  const dialog = page.getByRole('dialog', { name: 'Delete e2e-doomed?' })
  await page.keyboard.press('Escape')
  await expect(dialog).toHaveCount(0)
  expect(changes).toEqual([])
  await automation(page).getByRole('button', { name: 'Delete schedule' }).click()
  await dialog.getByRole('button', { name: 'Delete schedule' }).click()
  await expect(dialog).toHaveCount(0)
  await expect(list.getByRole('button', { name: /e2e-doomed/ })).toHaveCount(0)
  await expect(list.getByRole('button', { name: /e2e-kept/ })).toHaveCount(1)
  expect(changes).toEqual([`DELETE /api/cron/${doomed}`])
})

test('the schedule helper writes the schedule from plain choices, and Cancel changes nothing', async ({ page }) => {
  await schedule(page, 'e2e-helper')
  const changes = writes(page)
  await page.goto('/automation/schedules?ui=new')
  await automation(page).getByRole('region', { name: 'Schedules' }).getByRole('button', { name: /e2e-helper/ }).click()
  await automation(page).getByRole('button', { name: 'Help me set it up' }).click()
  const dialog = page.getByRole('dialog', { name: 'Set up the schedule' })
  await expect(dialog.getByRole('button', { name: 'Every day' })).toHaveAttribute('aria-pressed', 'true')
  await expect(dialog.getByLabel('At what time')).toHaveValue('03:00')
  await dialog.getByRole('button', { name: 'Cancel' }).click()
  await expect(dialog).toHaveCount(0)
  await automation(page).getByRole('button', { name: 'Help me set it up' }).click()
  await dialog.getByRole('button', { name: 'Every week' }).click()
  await dialog.getByLabel('Day', { exact: true }).selectOption('Friday')
  await dialog.getByLabel('At what time').fill('25:00')
  await expect(dialog.getByLabel('At what time')).toHaveAccessibleDescription(/24-hour time/)
  await expect(dialog.getByRole('button', { name: 'Use this schedule' })).toBeDisabled()
  await dialog.getByLabel('At what time').fill('17:30')
  await dialog.getByLabel('Time zone').selectOption('Europe/Berlin')
  await expect(dialog).toContainText('Runs every Friday at 17:30, Europe/Berlin')
  await dialog.getByRole('button', { name: 'Technical details' }).click()
  await expect(dialog).toContainText('30 17 * * 5')
  await dialog.getByRole('button', { name: 'Use this schedule' }).click()
  await expect(page.getByLabel('Schedule', { exact: true })).toHaveValue('30 17 * * 5')
  await expect(page.getByLabel('Time zone')).toHaveValue('Europe/Berlin')
  await expect(automation(page).getByRole('button', { name: 'Save changes' })).toBeEnabled()
  expect(changes).toEqual([])
})

/** A channel made through the API. */
async function channel(page: Page, data: Record<string, unknown>): Promise<void> {
  const made = await page.request.post('/api/channels', { data })
  expect(made.ok()).toBe(true)
}

test('channels are listed with who may write, open without a token, and a failed load never looks empty', async ({ page }) => {
  await channel(page, { id: 'e2e-oncall', kind: 'signal', label: 'e2e on-call', account: '+447700900001', allow_from: ['+447700900117', '+447700900163'] })
  const changes = writes(page)
  await page.goto('/automation/channels?ui=new')
  const list = automation(page).getByRole('region', { name: 'Channels' })
  await expect(list.getByRole('button', { name: /Signal: e2e on-call/ })).toContainText('2 people may write')
  await list.getByRole('button', { name: /Signal: e2e on-call/ }).click()
  await expect(automation(page).getByRole('heading', { name: 'Signal: e2e on-call' })).toBeVisible()
  await expect(automation(page).getByRole('list', { name: 'Who may write' })).toContainText('+447700900117')

  let fail = true
  await page.route('**/api/channels', (route) => (fail ? route.fulfill({ status: 503, contentType: 'application/json', body: '{"error":"config unreadable"}' }) : route.continue()))
  await page.reload()
  await expect(list).toContainText('List not loaded')
  const card = automation(page).getByRole('alert')
  await expect(card).toContainText('Could not load your channels')
  fail = false
  await card.getByRole('button', { name: 'Try again' }).click()
  await expect(list.getByRole('button', { name: /Signal: e2e on-call/ })).toBeVisible()
  expect(changes).toEqual([])
})

test('with the vault locked, a Telegram channel shows why in place of a form that could be saved', async ({ page }) => {
  await page.route('**/api/channels', (route) => route.fulfill({
    status: 200,
    contentType: 'application/json',
    body: JSON.stringify([{ id: 'team', kind: 'telegram', label: 'team bot', account: null, textChunkLimit: null, allowFrom: ['100000001'], authStatus: 'vault-locked' }]),
  }))
  await page.goto('/automation/channels?ui=new')
  await automation(page).getByRole('region', { name: 'Channels' }).getByRole('button', { name: /Telegram: team bot/ }).click()
  const card = automation(page).getByRole('alert')
  await expect(card).toContainText("Seal cannot read the channel's token")
  await expect(card).toContainText('A channel that is already running may keep working')
  await expect(automation(page).getByRole('button', { name: /Save/ })).toHaveCount(0)
  await expect(automation(page).getByRole('textbox')).toHaveCount(0)
})

test('editing a channel: remove a person, save, and Seal says it takes effect after a restart', async ({ page }) => {
  await channel(page, { id: 'e2e-edit-ch', kind: 'signal', label: 'e2e edit', account: '+447700900001', allow_from: ['+447700900117', '+447700900163'] })
  const bodies: string[] = []
  page.on('request', (r) => { if (r.method() === 'PUT' && r.url().includes('/api/channels/')) bodies.push(r.postData() ?? '') })
  await page.goto('/automation/channels?ui=new')
  const list = automation(page).getByRole('region', { name: 'Channels' })
  await list.getByRole('button', { name: /Signal: e2e edit/ }).click()
  await expect(automation(page).getByRole('radio', { name: /Anyone/ })).toBeDisabled()
  await automation(page).getByRole('button', { name: 'Remove +447700900117' }).click()
  await page.getByLabel('Label').fill('e2e edited')
  await expect(list.getByRole('button', { name: /Signal: e2e edit/ })).toContainText('Unsaved')
  await page.reload()
  await expect(page.getByLabel('Label')).toHaveValue('e2e edited')
  expect(bodies).toEqual([])
  await automation(page).getByRole('button', { name: 'Save changes' }).click()
  await expect(automation(page).getByRole('status').filter({ hasText: 'Takes effect after Seal restarts' })).toBeVisible()
  await expect(list.getByRole('button', { name: /Signal: e2e edited/ })).toContainText('1 person may write')
  expect(bodies).toEqual(['{"label":"e2e edited","allow_from":["+447700900163"]}'])
  const stored = ((await (await page.request.get('/api/channels')).json()) as { id: string }[]).find((c) => c.id === 'e2e-edit-ch')
  expect(stored).toMatchObject({ label: 'e2e edited', allowFrom: ['+447700900163'] })
})

test('a new bot token is write-only: sent once with Save, never shown or kept, and the field is cleared', async ({ page }) => {
  await channel(page, { id: 'e2e-tg', kind: 'telegram', label: 'e2e bot', token: '111:first-example-token', allow_from: ['100000001'] })
  const bodies: string[] = []
  page.on('request', (r) => { if (r.method() !== 'GET' && r.url().includes('/api/channels')) bodies.push(r.postData() ?? '') })
  await page.goto('/automation/channels?ui=new')
  await automation(page).getByRole('region', { name: 'Channels' }).getByRole('button', { name: /Telegram: e2e bot/ }).click()
  const field = page.getByLabel('Bot token')
  await expect(field).toHaveAttribute('type', 'password')
  await expect(field).toHaveValue('')
  await expect(field).toHaveAttribute('placeholder', 'A token is set')
  await expect(automation(page)).not.toContainText('first-example-token')
  await field.fill('222:second-example-token')
  await automation(page).getByRole('button', { name: 'Save changes' }).click()
  await expect(automation(page).getByRole('status').filter({ hasText: /^Saved/ })).toBeVisible()
  await expect(field).toHaveValue('')
  expect(bodies).toEqual(['{"token":"222:second-example-token"}'])
  expect(await page.evaluate(() => JSON.stringify({ ...sessionStorage, ...localStorage }))).not.toContain('example-token')
  expect(JSON.stringify(await (await page.request.get('/api/channels')).json())).not.toContain('example-token')
})
