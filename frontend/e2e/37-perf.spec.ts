import { test, expect } from './fixtures'

async function sessionWithReply(page: import('@playwright/test').Page): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: 'hello there' } })).ok()).toBe(true)
  await expect.poll(async () => {
    const entries = (await (await page.request.get(`/api/sessions/${id}/transcript`)).json()) as { direction: string }[]
    return entries.some((e) => e.direction === 'response')
  }, { timeout: 15_000 }).toBe(true)
  return id
}

const panel = (page: import('@playwright/test').Page) => page.getByRole('complementary', { name: 'Performance' })

test('Ctrl+Shift+P shows the performance panel, which times loading a session; the choice is kept', async ({ page }) => {
  const id = await sessionWithReply(page)
  await page.goto(`/sessions/${id}?ui=new`)
  await expect(page.getByRole('region', { name: 'Messages' })).toContainText('hello there')
  await expect(panel(page)).toHaveCount(0)

  await page.keyboard.press('Control+Shift+P')
  await expect(panel(page)).toBeVisible()
  expect(await page.evaluate(() => localStorage.getItem('seal.perf'))).toBe('1')

  // Loading the session again is timed from the start.
  await page.reload()
  const p = panel(page)
  await expect(p.getByRole('region', { name: 'Transcript' })).toContainText('transcript.load')
  await expect(p.getByRole('region', { name: 'Server' })).toContainText('server.GET /api/sessions/:id/transcript')
  // The gateway's own phases of that load, from its Server-Timing header.
  await expect(p.getByRole('region', { name: 'Server' })).toContainText('server.GET /api/sessions/:id/transcript.total')
  await expect(p.getByRole('region', { name: 'Render' })).toContainText('render.transcript.commit')

  await page.keyboard.press('Control+Shift+P')
  await expect(panel(page)).toHaveCount(0)
  expect(await page.evaluate(() => localStorage.getItem('seal.perf'))).toBeNull()
})

test('a setting made in the earlier app carries over', async ({ page }) => {
  const id = await sessionWithReply(page)
  await page.addInitScript(() => localStorage.setItem('seal.perf', '1'))
  await page.goto(`/sessions/${id}?ui=new`)
  await expect(panel(page).getByRole('region', { name: 'Transcript' })).toContainText('transcript.rows')
})
