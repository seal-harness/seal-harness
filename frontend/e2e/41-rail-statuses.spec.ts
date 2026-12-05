import type { Page } from '@playwright/test'
import { expect, test } from './fixtures'

/**
 * Design §6.4.1: the one journey that had no home in any unit. It is the only
 * automated browser-level proof of requirement 10's reload clause, and
 * requirement 13 needs it for items 4, 8 and 10.
 */

/** A session with one finished turn, made through the API. */
async function sessionWithTurn(page: Page, message: string): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  const sent = await page.request.post(`/api/sessions/${id}/send`, { data: { message } })
  expect(sent.ok()).toBe(true)
  return id
}

/** Waits until the session's turn has written its reply. */
async function replied(page: Page, id: string): Promise<void> {
  await expect.poll(async () => {
    const entries = await (await page.request.get(`/api/sessions/${id}/transcript`)).json()
    return (entries as { direction: string }[]).some((e) => e.direction === 'response')
  }).toBe(true)
}

test('park a session, see it under Backlog at every window, promote it back, and reload', async ({ page }) => {
  const title = `Rail statuses ${Date.now()}`
  const id = await sessionWithTurn(page, title)
  await replied(page, id)
  await page.goto(`/sessions/${id}?ui=new`)
  const rail = page.getByRole('navigation', { name: 'Sessions' })
  const head = page.locator('.page-head')

  // It starts in Active.
  await expect(rail.getByRole('link', { name: new RegExp(title) })).toBeVisible()

  // Park it: it leaves Active and the Backlog fold appears holding one.
  await head.getByRole('button', { name: /^Change status for/ }).click()
  await page.getByRole('menuitem', { name: 'Backlog' }).click()
  await expect(rail.getByRole('button', { name: /Backlog \(1\)/ })).toBeVisible()
  await expect(rail.getByRole('link', { name: new RegExp(title) })).toHaveCount(0)

  // Narrowing the window to Today must NOT hide it: Backlog never thins.
  await rail.getByRole('radio', { name: 'Today' }).click()
  await rail.getByRole('button', { name: /Backlog \(1\)/ }).click()
  const row = rail.getByRole('link', { name: new RegExp(title) })
  await expect(row).toBeVisible()

  // Promote it back to Active from the row's own menu. The row's menu is a
  // SIBLING of its anchor, and it is invisible until the row is hovered (or
  // focused), so hover first — that is also what proves requirement 3's hover
  // half is real rather than a hidden control.
  const wrap = rail.locator('.srow-wrap', { has: page.getByRole('link', { name: new RegExp(title) }) })
  await wrap.hover()
  await wrap.getByRole('button', { name: /Change status for/ }).click()
  await page.getByRole('menuitem', { name: 'Active' }).click()
  await expect(rail.getByRole('link', { name: new RegExp(title) })).toBeVisible()
  await expect(rail.getByRole('button', { name: /Backlog \(1\)/ })).toHaveCount(0)

  // Requirement 10: the status holds across a reload.
  await page.reload()
  await expect(rail.getByRole('link', { name: new RegExp(title) })).toBeVisible()
  await expect(head.getByRole('button', { name: /currently Active/ })).toBeVisible()
})
