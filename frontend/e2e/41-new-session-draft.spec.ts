import { test, expect } from './fixtures'

/**
 * The new-session box keeps what was typed, so a person can look at another
 * session and come back to it. Once a session is started, its first message
 * has gone with it: the next session must not start with the last one's text.
 */
const message = (page: import('@playwright/test').Page) => page.getByRole('textbox', { name: 'First message to the agent' })
const start = (page: import('@playwright/test').Page) => page.getByRole('button', { name: 'Start session' })

test('a started session takes its first message with it: New session opens an empty box', async ({ page }) => {
  await page.goto('/?ui=new')
  const first = `First session's words ${Date.now()}`
  await message(page).fill(first)
  await start(page).click()
  await expect(page).toHaveURL(/\/sessions\/[^/?]+/)

  // The same way the person does it: New session, from the session list.
  await page.getByRole('navigation', { name: 'Sessions' }).getByRole('link', { name: 'New session', exact: true }).click()
  await expect(page).toHaveURL(/\/$|\/\?/)
  await expect(message(page)).toHaveValue('')
})

test('the text is gone even when the person opens another session while the start is still underway', async ({ page }) => {
  // Hold the answer that makes the session, so the page can be left mid-start.
  let release!: () => void
  const held = new Promise<void>((r) => (release = r))
  await page.route('**/api/sessions/new', async (route) => {
    await held
    await route.continue()
  })

  // A session to open while the start is underway, made through the gateway
  // rather than the box (the route above would hold that one too).
  await page.unroute('**/api/sessions/new')
  const earlier = `Earlier ${Date.now()}`
  const earlierId = (await (await page.request.post('/api/sessions/new', { data: {} })).json()).session_id as string
  await page.request.post(`/api/sessions/${earlierId}/send`, { data: { message: earlier } })
  await page.route('**/api/sessions/new', async (route) => {
    await held
    await route.continue()
  })

  await page.goto('/?ui=new')
  const text = `Left mid-start ${Date.now()}`
  await message(page).fill(text)
  await start(page).click()
  // The page says a start is underway, and holds the answer.
  await expect(page.getByRole('button', { name: 'Starting…' })).toBeVisible()

  // Away by the list, as a person does: the page stays, the start page is gone.
  await page.getByRole('navigation', { name: 'Sessions' }).getByRole('link', { name: new RegExp(earlier) }).click()
  await expect(page).toHaveURL(new RegExp(`/sessions/${earlierId}`))
  release()

  // New session again, from the list: the box is empty, not the last prompt.
  await page.getByRole('navigation', { name: 'Sessions' }).getByRole('link', { name: 'New session', exact: true }).click()
  await expect(page).toHaveURL(/\/$|\/\?/)
  await expect(message(page)).toHaveValue('')
})

test('the typed text survives looking at another session and coming back, until it is started', async ({ page }) => {
  const earlier = (await (await page.request.post('/api/sessions/new', { data: {} })).json()).session_id as string
  await page.goto('/?ui=new')
  await message(page).fill('half a thought')
  await page.goto(`/sessions/${earlier}?ui=new`)
  await page.goto('/?ui=new')
  await expect(message(page)).toHaveValue('half a thought')
})
