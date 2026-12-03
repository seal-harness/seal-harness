import { test, expect } from './fixtures'

/**
 * What a click takes you to is a real link: its address opens the same page
 * in a new tab, and Ctrl or Cmd click opens it there while this tab stays.
 */

test('a session in the list and a top-bar area open on their own in a new tab', async ({ page, context }) => {
  const word = `Linked ${Date.now()}`
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: word } })).ok()).toBe(true)
  await page.goto('/?ui=new')

  const row = page.getByRole('navigation', { name: 'Sessions' }).getByRole('link', { name: new RegExp(word) })
  const rowHref = await row.getAttribute('href')
  expect(rowHref).toBe(`/sessions/${encodeURIComponent(id)}`)
  const settings = page.getByRole('navigation', { name: 'Main' }).getByRole('link', { name: 'Settings' })
  expect(await settings.getAttribute('href')).toBe('/settings')

  // The address alone, in a fresh tab, brings up the session.
  const tab = await context.newPage()
  await tab.goto(rowHref!)
  await expect(tab.getByRole('navigation', { name: 'Sessions' }).getByRole('link', { name: new RegExp(word) })).toHaveAttribute('aria-current', 'page')
  await expect(tab.getByRole('region', { name: 'Messages' })).toContainText(word)
  await tab.close()

  // Ctrl or Cmd click opens Settings in another tab; this one stays on the start page.
  const [opened] = await Promise.all([context.waitForEvent('page'), settings.click({ modifiers: ['ControlOrMeta'] })])
  await opened.waitForLoadState()
  await expect(opened).toHaveURL(/\/settings/)
  await expect(opened.getByRole('navigation', { name: 'Main' }).getByRole('link', { name: 'Settings' })).toHaveAttribute('aria-current', 'page')
  await expect(page).toHaveURL(/\/(\?ui=new)?$/)
  await opened.close()

  // A plain click stays in this tab.
  await row.click()
  await expect(page).toHaveURL(new RegExp(`/sessions/${id}`))
  expect(context.pages()).toHaveLength(1)
})
