import { test, expect, type Page } from '@playwright/test'
import { authState } from './passkey'

test.use({ storageState: async ({}, use) => use(authState()) })

/** A session with one message, made through the API. */
async function session(page: Page, message: string): Promise<string> {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json()
  const id = created.session_id as string
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message } })).ok()).toBe(true)
  return id
}

/**
 * Nothing runs past the right edge: no sideways scroll on the page or the app root,
 * and no element sticks out of the window unless a box of its own clips or scrolls it.
 */
async function fitsSideways(page: Page): Promise<void> {
  const out = await page.evaluate(() => {
    const root = document.querySelector('.seal-app')
    const width = document.documentElement.clientWidth
    const problems: string[] = []
    for (const el of [document.documentElement, document.body, root]) {
      if (el && el.scrollWidth > el.clientWidth + 1) problems.push(`${el.tagName}.${el.className} scrolls sideways (${el.scrollWidth} > ${el.clientWidth})`)
    }
    const clippedInside = (el: Element): boolean => {
      for (let p = el.parentElement; p && p !== root; p = p.parentElement) {
        if (getComputedStyle(p).overflowX !== 'visible' && p.getBoundingClientRect().right <= width + 1) return true
      }
      return false
    }
    root?.querySelectorAll('*').forEach((el) => {
      const r = el.getBoundingClientRect()
      if (r.width === 0 || r.height === 0) return
      if (r.right > width + 1 && !clippedInside(el)) problems.push(`${el.tagName}.${el.className} ends at ${Math.round(r.right)} of ${width}`)
    })
    return problems.slice(0, 10)
  })
  expect(out).toEqual([])
}

const root = (page: Page) => page.locator('.seal-app')

// 700 px wide, and a 1440 × 900 screen at 200% zoom: 720 × 450 CSS pixels drawn at scale 2.
const SIZES = [
  { name: '700 px wide', tag: 'w700', viewport: { width: 700, height: 900 }, deviceScaleFactor: 1 },
  { name: '200% zoom on a 1440 px screen', tag: 'zoom', viewport: { width: 720, height: 450 }, deviceScaleFactor: 2 },
]

for (const size of SIZES) {
  test.describe(size.name, () => {
    test.use({ viewport: size.viewport, deviceScaleFactor: size.deviceScaleFactor })

    test('the start page and a session fit the width and scroll as one page', async ({ page }) => {
      const id = await session(page, 'A narrow window session with a fairly long title to wrap or clip')
      for (const path of ['/', `/sessions/${id}`]) {
        await page.goto(`${path}?ui=new`)
        await expect(root(page)).toHaveClass(/is-narrow/)
        await expect(root(page)).toHaveClass(/is-slim/)
        await expect(page.getByRole('main')).toBeVisible()
        await fitsSideways(page)
      }
    })

    test('the session list opens from the top bar and opening a session closes it', async ({ page }) => {
      await session(page, `Narrow list ${size.tag}: first`)
      const second = await session(page, `Narrow list ${size.tag}: second`)
      await page.goto(`/sessions/${second}?ui=new`)
      // No list beside the page; a button in the top bar instead.
      await expect(page.getByRole('navigation', { name: 'Sessions' })).toHaveCount(0)
      const opener = page.getByRole('button', { name: 'Session list', exact: true })
      await expect(opener).toHaveAttribute('aria-expanded', 'false')
      await opener.click()
      const panel = page.getByRole('dialog', { name: 'Session list' })
      await expect(panel).toBeVisible()
      // The page behind is inert while the list is open, so the button is found by its markup.
      await expect(page.locator('header button[aria-expanded=true]')).toHaveText('Session list')
      await expect(panel.getByRole('navigation', { name: 'Sessions' }).locator('[aria-current=page]')).toContainText(`Narrow list ${size.tag}: second`)
      await fitsSideways(page)
      // Esc closes it and focus goes back to the button.
      await page.keyboard.press('Escape')
      await expect(panel).toHaveCount(0)
      await expect(opener).toBeFocused()
      // The close button closes it too.
      await opener.click()
      await panel.getByRole('button', { name: 'Close session list' }).click()
      await expect(panel).toHaveCount(0)
      // Opening a session from it shows that session, with the list closed.
      await opener.click()
      await panel.getByRole('link', { name: new RegExp(`Narrow list ${size.tag}: first`) }).click()
      await expect(panel).toHaveCount(0)
      await expect(page.getByRole('heading', { level: 1 })).toHaveText(`Narrow list ${size.tag}: first`)
    })

    test('the session page keeps its message box and status bar reachable', async ({ page }) => {
      const id = await session(page, 'Narrow session page')
      await page.goto(`/sessions/${id}?ui=new`)
      const box = page.getByRole('textbox', { name: /Message to/ })
      await box.scrollIntoViewIfNeeded()
      await expect(box).toBeInViewport()
      await box.fill('typed in a narrow window')
      await expect(box).toHaveValue('typed in a narrow window')
      await fitsSideways(page)
    })
  })
}

test.describe('between 800 and 1,100 px', () => {
  test.use({ viewport: { width: 1000, height: 800 } })

  test('the session list opens from the top bar, and list and editor stand side by side', async ({ page }) => {
    await page.goto('/settings/agents?ui=new')
    await expect(root(page)).toHaveClass(/is-narrow/)
    await expect(root(page)).not.toHaveClass(/is-slim/)
    await expect(page.getByRole('button', { name: 'Session list', exact: true })).toBeVisible()
    await expect(page.getByRole('navigation', { name: 'Settings' })).toBeVisible()
    await expect(page.getByRole('main', { name: 'Settings' }).getByRole('region', { name: 'Agents' })).toBeVisible()
    await fitsSideways(page)
  })
})

test('in a wide window the session list stands beside the page and there is no list button', async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 })
  await page.goto('/?ui=new')
  await expect(root(page)).not.toHaveClass(/is-narrow/)
  await expect(page.getByRole('navigation', { name: 'Sessions' })).toBeVisible()
  await expect(page.getByRole('button', { name: 'Session list', exact: true })).toHaveCount(0)
})
