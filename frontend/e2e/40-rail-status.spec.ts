import { test, expect } from './fixtures'

/**
 * The session list and the session's page head say the same thing about a
 * running turn, also when the list was loaded while the turn waited for a
 * person.
 */

test('a turn that goes on after a question shows as Working in the session list, as in the page head', async ({ page }) => {
  const word = `Proceed ${Date.now()}`
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: `slow ask: ${word}? | Yes | No` } })).ok()).toBe(true)
  await expect.poll(async () => (await (await page.request.get(`/api/sessions/${id}/questions`)).json()).length).toBe(1)
  // The page, and so its session list, loads while the turn waits for the answer.
  await page.goto(`/sessions/${id}?ui=new`)
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  const row = rail.getByRole('link', { name: new RegExp(word) })
  await expect(row.locator('[aria-label="Needs you"]')).toBeVisible()
  await page.getByRole('region', { name: 'Question' }).getByRole('button', { name: 'Yes' }).click()
  // The turn goes on with a long reply.
  const head = page.locator('.page-head')
  await expect(head.locator('.pill')).toHaveText('Working')
  await expect(row.locator('[aria-label="Working"]')).toBeVisible()
  await expect(rail.locator('.rail-group', { hasText: 'Active tabs' })).toBeVisible()
  // A reload while it runs lists it under Working too.
  await page.reload()
  await expect(head.locator('.pill')).toHaveText('Working')
  await expect(row.locator('[aria-label="Working"]')).toBeVisible()
  await page.request.post(`/api/sessions/${id}/stop`)
})
