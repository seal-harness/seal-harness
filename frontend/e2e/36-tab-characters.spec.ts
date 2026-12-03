import type { APIRequestContext, Page } from '@playwright/test'
import { test, expect } from './fixtures'

type Tab = { index: number; kind: string; label: string | null; session_id: string | null }

const tabs = async (request: APIRequestContext): Promise<Tab[]> => (await (await request.get('/api/tabs')).json()) as Tab[]

/** The character a chat channel uses for a tab: 0-9, then a-z. */
const char = (index: number) => (index < 10 ? String(index) : String.fromCharCode(97 + index - 10))

const rail = (page: Page) => page.getByRole('navigation', { name: 'Sessions', exact: true })

/** Earlier tests fill the gateway's 36 tab slots: close session tabs until a few are free (the sessions stay). */
async function freeSlots(request: APIRequestContext, wanted: number) {
  for (let i = 0; i < 40; i++) {
    const open = await tabs(request)
    const spare = open.find((t) => t.kind !== 'harness')
    if (open.length + wanted <= 36 || !spare) return
    expect((await request.post(`/api/tabs/${spare.index}/close`)).ok()).toBe(true)
  }
}

/** A session in a tab of its own, with a name to find its row by. */
async function sessionInTab(request: APIRequestContext, name: string): Promise<string> {
  const res = await request.post('/api/tabs/new', { data: { kind: 'provider' } })
  expect(res.ok()).toBe(true)
  const id = ((await res.json()) as { session_id: string }).session_id
  expect((await request.put(`/api/sessions/${id}/description`, { data: { description: name } })).ok()).toBe(true)
  return id
}

const indexOf = async (request: APIRequestContext, id: string) => (await tabs(request)).find((t) => t.session_id === id)?.index

test("rows show their tab's character, which follows the tabs as they change, and the session head says how to write to it", async ({ page, context }) => {
  await context.grantPermissions(['clipboard-read', 'clipboard-write'])
  await freeSlots(page.request, 3)
  const stamp = Date.now()
  const first = await sessionInTab(page.request, `tab-first-${stamp}`)
  const second = await sessionInTab(page.request, `tab-second-${stamp}`)
  await page.goto('/?ui=new')
  const row = (name: string) => rail(page).getByRole('link').filter({ hasText: name })
  const at = (await indexOf(page.request, second))!
  await expect(row(`tab-second-${stamp}`).getByRole('img', { name: `Tab ${char(at)}` })).toBeVisible()

  await row(`tab-second-${stamp}`).click()
  const head = page.getByRole('main', { name: 'Session' })
  await expect(head.getByText(`/${char(at)} <message>`)).toBeVisible()
  await head.getByRole('button', { name: `Copy /${char(at)}` }).click()
  await expect(head.getByRole('button', { name: `Copy /${char(at)}` })).toHaveText('Copied')
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(`/${char(at)} `)

  // Closing the first tab renumbers the ones after it; the row and the head follow without a reload.
  const firstAt = (await indexOf(page.request, first))!
  expect(firstAt).toBeLessThan(at)
  expect((await page.request.post(`/api/tabs/${firstAt}/close`)).ok()).toBe(true)
  const now = (await indexOf(page.request, second))!
  expect(now).toBe(at - 1)
  await expect(row(`tab-second-${stamp}`).getByRole('img', { name: `Tab ${char(now)}` })).toBeVisible()
  await expect(head.getByText(`/${char(now)} <message>`)).toBeVisible()
  // A session without a tab has no character.
  await expect(row(`tab-first-${stamp}`).getByRole('img', { name: /^Tab / })).toHaveCount(0)
})

test('a harness row shows its tab character, and its page says how to write to it', async ({ page }) => {
  const label = `e2e-tabchar-${Date.now()}`
  await freeSlots(page.request, 2)
  try {
    expect((await page.request.post('/api/tabs/new', { data: { kind: 'harness', harness_id: label } })).ok()).toBe(true)
    const index = (await tabs(page.request)).filter((t) => t.label === label).pop()!.index
    await page.goto('/?ui=new')
    const row = rail(page).getByRole('link').filter({ hasText: label })
    await expect(row.getByRole('img', { name: `Tab ${char(index)}` })).toHaveAttribute('title', `Tab ${char(index)}. From Telegram or Signal: /${char(index)} <message>`)
    await expect(row.getByText(label)).toHaveAttribute('title', label)
    await row.click()
    await expect(page.getByRole('main', { name: 'Harness' }).getByText(`/${char(index)} <message>`)).toBeVisible()
  } finally {
    for (const t of (await tabs(page.request)).filter((x) => x.label === label)) await page.request.post(`/api/tabs/${t.index}/close`)
  }
})
