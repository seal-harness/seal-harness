import type { APIRequestContext, Page } from '@playwright/test'
import { test, expect } from './fixtures'

type Tab = { index: number; kind: string; label: string | null; session_id: string | null }

const tabs = async (request: APIRequestContext): Promise<Tab[]> => (await (await request.get('/api/tabs')).json()) as Tab[]

/**
 * Earlier tests in this worker's gateway open sessions as tabs, and the
 * gateway has 36 slots: when all are taken, free one by closing a session's
 * tab (the session itself stays).
 */
async function freeTab(request: APIRequestContext): Promise<void> {
  const open = await tabs(request)
  const spare = open.find((t) => t.kind !== 'harness')
  if (open.length >= 36 && spare) expect((await request.post(`/api/tabs/${spare.index}/close`)).ok()).toBe(true)
}

/** A harness tab, as Seal registers one (its name goes in `harness_id`); no tmux window is needed for the list. */
async function newHarness(request: APIRequestContext, label: string): Promise<number> {
  await freeTab(request)
  const res = await request.post('/api/tabs/new', { data: { kind: 'harness', harness_id: label } })
  expect(res.ok()).toBe(true)
  // The answer's tab_index is not the listed index once other tabs are open, so the list says where it is.
  const t = (await tabs(request)).filter((x) => x.label === label).pop()
  expect(t).toBeDefined()
  return t!.index
}

/** Harness tabs stay in the worker's gateway, so each test closes the ones it made. */
async function closeAll(request: APIRequestContext, label: string) {
  for (let i = 0; i < 10; i++) {
    const t = (await tabs(request)).find((x) => x.label === label)
    if (!t) return
    await request.post(`/api/tabs/${t.index}/close`)
  }
}

const rail = (page: Page) => page.getByRole('navigation', { name: 'Sessions', exact: true })

test('a harness is listed under Harnesses, opens its own page under Sessions, and Destroy takes it away', async ({ page }) => {
  const label = `e2e-harness-${Date.now()}`
  try {
    await page.goto('/?ui=new')
    await expect(rail(page)).toBeVisible()
    const index = await newHarness(page.request, label)
    // The list follows live: the new harness shows without a reload.
    const row = rail(page).getByRole('link').filter({ hasText: label })
    await expect(row).toContainText('Running')
    await expect(rail(page).getByRole('button', { name: /Harnesses/ })).toHaveAttribute('aria-expanded', 'true')
    await row.click()
    await expect(page).toHaveURL(new RegExp(`/sessions/harness/${index}`))
    await expect(page.getByRole('navigation', { name: 'Main' }).locator('[aria-current=page]')).toHaveText('Sessions')
    const main = page.getByRole('main', { name: 'Harness' })
    await expect(main.getByRole('heading', { name: label })).toBeVisible()
    await expect(main.getByText('No session associated yet.')).toBeVisible()
    await expect(main.getByRole('button', { name: 'Close tab' })).toBeVisible()
    await main.getByRole('button', { name: 'Destroy harness' }).click()
    await expect(page).toHaveURL(/\/\?ui=new$|\/$/)
    await expect(row).toHaveCount(0)
    expect((await tabs(page.request)).some((t) => t.label === label)).toBe(false)
  } finally {
    await closeAll(page.request, label)
  }
})

test('the Harnesses group closes, and opens again when a new harness appears', async ({ page }) => {
  const label = `e2e-group-${Date.now()}`
  try {
    await newHarness(page.request, label)
    await page.goto('/?ui=new')
    const group = rail(page).getByRole('button', { name: /Harnesses/ })
    await group.click()
    await expect(group).toHaveAttribute('aria-expanded', 'false')
    await expect(rail(page).getByRole('link').filter({ hasText: label })).toHaveCount(0)
    await newHarness(page.request, label)
    await expect(group).toHaveAttribute('aria-expanded', 'true')
    await expect(rail(page).getByRole('link').filter({ hasText: label })).toHaveCount(2)
  } finally {
    await closeAll(page.request, label)
  }
})

test("today's /tab/<n> address leads to the tab's session, or to the harness's page", async ({ page }) => {
  const label = `e2e-tab-${Date.now()}`
  try {
    const harness = await newHarness(page.request, label)
    await page.goto(`/tab/${harness}?ui=new`)
    await expect(page).toHaveURL(new RegExp(`/sessions/harness/${harness}\\?ui=new`))
    await expect(page.getByRole('main', { name: 'Harness' }).getByRole('heading', { name: label })).toBeVisible()

    const id = (await (await page.request.post('/api/sessions/new', { data: {} })).json()).session_id as string
    let sessionTab = (await tabs(page.request)).find((t) => t.session_id === id)
    if (!sessionTab) {
      await freeTab(page.request)
      expect((await page.request.post('/api/tabs/new', { data: { kind: 'resume', session_id: id } })).ok()).toBe(true)
      sessionTab = (await tabs(page.request)).find((t) => t.session_id === id)
    }
    await page.goto(`/tab/${sessionTab!.index}?ui=new`)
    await expect(page).toHaveURL(new RegExp(`/sessions/${id}\\?ui=new`))

    await page.goto('/tab/999?ui=new')
    await expect(page).toHaveURL(/\/\?ui=new$/)
  } finally {
    await closeAll(page.request, label)
  }
})
