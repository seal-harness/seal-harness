import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'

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

    test('every main page fits the width and scrolls as one page', async ({ page }) => {
      const id = await session(page, 'A narrow window session with a fairly long title to wrap or clip')
      // A session waiting on a question: the question card, its choices and the step that asked.
    const asking = await session(page, 'ask: Shall I update the description? | Yes | No')
    await expect.poll(async () => (await (await page.request.get(`/api/sessions/${asking}/questions`)).json()).length).toBe(1)
    for (const path of ['/', `/sessions/${id}`, `/sessions/${asking}`, '/settings/agents', '/settings/providers', '/settings/skills', '/settings/repositories', '/settings/secrets', '/settings/access', '/automation/schedules', '/automation/channels']) {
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

    test('settings: the menu is a select, and list and editor are two steps with a way back', async ({ page }) => {
      await page.request.post('/api/agents', { data: { id: `e2e-agent-${size.tag}`, provider: 'ollama', model: 'gemma4:31b', system: 'Narrow.', tools: [] } })
      await page.goto('/settings/agents?ui=new')
      const main = page.getByRole('main', { name: 'Settings' })
      await expect(page.getByRole('navigation', { name: 'Settings' })).toHaveCount(0)
      const area = main.getByLabel('Settings area')
      await expect(area).toHaveValue('agents')
      const list = main.getByRole('region', { name: 'Agents' })
      await expect(list).toBeVisible()
      await expect(main.getByRole('button', { name: 'Agents' })).toHaveCount(0)
      await list.getByRole('button', { name: new RegExp(`e2e-agent-${size.tag}`) }).click()
      await expect(list).toBeHidden()
      await expect(main.getByRole('heading', { name: `e2e-agent-${size.tag}` })).toBeVisible()
      const back = main.getByRole('button', { name: 'Agents' })
      await expect(back).toBeFocused()
      await fitsSideways(page)
      await back.click()
      await expect(list).toBeVisible()
      await expect(main.getByRole('heading', { name: `e2e-agent-${size.tag}` })).toBeHidden()
      await expect(list.getByRole('button', { name: new RegExp(`e2e-agent-${size.tag}`) })).toBeFocused()
      // The select opens another area at its own address, on its list step.
      await area.selectOption('Skills')
      await expect(page).toHaveURL(/\/settings\/skills/)
      await expect(main.getByRole('region', { name: 'Skills' })).toBeVisible()
    })

    test('settings: what was typed in the editor survives going back to the list', async ({ page }) => {
      await page.goto('/settings/repositories?ui=new')
      const main = page.getByRole('main', { name: 'Settings' })
      const list = main.getByRole('region', { name: 'Repositories' })
      await list.getByRole('button', { name: /Add (a )?repository/ }).first().click()
      await expect(list).toBeHidden()
      await page.getByLabel('Owner').fill('narrow-owner')
      await main.getByRole('button', { name: 'Repositories' }).click()
      await expect(list).toBeVisible()
      await list.getByRole('button', { name: /New repository/ }).click()
      await expect(page.getByLabel('Owner')).toHaveValue('narrow-owner')
    })

    test('settings: a list that failed to load shows its failure card, with Try again, under it', async ({ page }) => {
      const agent = `e2e-retry-${size.tag}`
      await page.request.post('/api/agents', { data: { id: agent, provider: 'ollama', model: 'gemma4:31b', system: 'Narrow.', tools: [] } })
      let fail = true
      await page.route('**/api/agents', (route) => (fail ? route.fulfill({ status: 500, contentType: 'application/json', body: '{"error":"boom"}' }) : route.continue()))
      await page.goto('/settings/agents?ui=new')
      const main = page.getByRole('main', { name: 'Settings' })
      await expect(main.getByRole('region', { name: 'Agents' })).toContainText('List not loaded')
      const card = main.getByRole('alert')
      await expect(card).toBeVisible()
      fail = false
      await card.getByRole('button', { name: 'Try again' }).click()
      await expect(main.getByRole('region', { name: 'Agents' }).getByRole('button', { name: new RegExp(agent) })).toBeVisible()
      await expect(card).toBeHidden()
    })

    test('automation: schedules are two steps too, and an edit survives the list step', async ({ page }) => {
      const made = await page.request.post('/api/cron', { data: { name: `e2e-narrow-${size.tag}`, schedule: '0 3 * * *', prompt: 'Check the dependencies.' } })
      expect(made.ok()).toBe(true)
      await page.goto('/automation/schedules?ui=new')
      const main = page.getByRole('main', { name: 'Automation' })
      await expect(main.getByLabel('Settings area')).toHaveValue('schedules')
      const list = main.getByRole('region', { name: 'Schedules' })
      await list.getByRole('button', { name: new RegExp(`e2e-narrow-${size.tag}`) }).click()
      await expect(list).toBeHidden()
      const message = main.getByLabel('Message to the agent')
      await message.fill('Check the dependencies, then report.')
      await fitsSideways(page)
      await main.getByRole('button', { name: 'Schedules' }).click()
      await expect(list.getByRole('button', { name: new RegExp(`e2e-narrow-${size.tag}`) })).toContainText('Unsaved')
      await list.getByRole('button', { name: new RegExp(`e2e-narrow-${size.tag}`) }).click()
      await expect(message).toHaveValue('Check the dependencies, then report.')
    })
  })
}

test.describe('between 800 and 1,100 px', () => {
  test.use({ viewport: { width: 1000, height: 800 } })

  test('the session list opens from the top bar on session pages only, and list and editor stand side by side', async ({ page }) => {
    await page.goto('/?ui=new')
    await expect(root(page)).toHaveClass(/is-narrow/)
    await expect(page.getByRole('button', { name: 'Session list', exact: true })).toBeVisible()
    await page.goto('/settings/agents?ui=new')
    await expect(root(page)).toHaveClass(/is-narrow/)
    await expect(root(page)).not.toHaveClass(/is-slim/)
    await expect(page.getByRole('main', { name: 'Settings' })).toBeVisible()
    await expect(page.getByRole('button', { name: 'Session list', exact: true })).toHaveCount(0)
    // Two lines of 32 px controls, 8 px apart, as drawn.
    const bar = await page.locator('header.topbar').boundingBox()
    const nav = await page.getByRole('navigation', { name: 'Main' }).boundingBox()
    expect(bar?.height).toBe(89)
    expect((nav?.y ?? 0) - (bar?.y ?? 0)).toBe(48)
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

test('the session list stands beside start, session and fork pages, and not beside settings, automation, files, machines or health', async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 })
  const id = await session(page, 'Rail check')
  const rail = page.getByRole('navigation', { name: 'Sessions', exact: true })
  for (const path of ['/', `/sessions/${id}`, `/sessions/${id}/fork/1`]) {
    await page.goto(`${path}?ui=new`)
    await expect(page.getByRole('main')).toBeVisible()
    await expect(rail).toBeVisible()
  }
  for (const path of ['/settings/agents', '/settings/appearance', '/automation/schedules', '/automation/channels', '/files', '/machines', '/health']) {
    await page.goto(`${path}?ui=new`)
    await expect(page.getByRole('main')).toBeVisible()
    await expect(rail).toHaveCount(0)
  }
})

test('the Files link in the top bar opens the files page', async ({ page }) => {
  await page.goto('/?ui=new')
  await expect(page.getByRole('navigation', { name: 'Main' }).getByRole('link')).toHaveText(['Sessions', 'Files', 'Machines', 'Settings'])
  await page.getByRole('navigation', { name: 'Main' }).getByRole('link', { name: 'Files' }).click()
  await expect(page).toHaveURL(/\/files/)
  await expect(page.getByRole('main', { name: 'Files' })).toBeVisible()
  await expect(page.getByRole('navigation', { name: 'Main' }).locator('[aria-current=page]')).toHaveText('Files')
})

/**
 * Every visible box in the app draws with the dark tokens: each background is clear or
 * a token, and each piece of text is in a token colour, so nothing light-only is left.
 */
async function drawsDark(page: Page): Promise<void> {
  const out = await page.evaluate(() => {
    const app = document.querySelector('.seal-app')
    if (!app) return ['no app root']
    // Every token's value, as the browser writes colours.
    const probe = document.createElement('span')
    app.append(probe)
    const tokens = new Set<string>()
    for (const t of ['bg', 'surface', 'sunken', 'raised', 'line', 'control', 'focus', 'text', 'muted', 'faint', 'acc', 'acc-text', 'acc-soft', 'on-acc', 'ok', 'ok-soft', 'warn', 'warn-soft', 'bad', 'bad-soft', 'overlay', 'scrim']) {
      probe.style.color = `var(--${t})`
      tokens.add(getComputedStyle(probe).color)
    }
    probe.remove()
    const clear = (c: string) => c === 'transparent' || /rgba\([^)]*,\s*0\)$/.test(c)
    const problems: string[] = []
    const name = (el: Element) => `${el.tagName.toLowerCase()}.${String(el.className).split(' ').join('.')}`
    app.querySelectorAll('*').forEach((el) => {
      const r = el.getBoundingClientRect()
      if (r.width === 0 || r.height === 0) return
      const s = getComputedStyle(el)
      if (s.visibility === 'hidden') return
      if (!clear(s.backgroundColor) && !tokens.has(s.backgroundColor)) problems.push(`${name(el)} background ${s.backgroundColor}`)
      const own = [...el.childNodes].some((n) => n.nodeType === Node.TEXT_NODE && n.textContent?.trim())
      if (own && !tokens.has(s.color)) problems.push(`${name(el)} text ${s.color}`)
    })
    return [...new Set(problems)].slice(0, 12)
  })
  expect(out).toEqual([])
}

test.describe('dark theme', () => {
  test.use({ colorScheme: 'dark', viewport: { width: 1440, height: 900 } })

  test('every area draws with the dark tokens', async ({ page }) => {
    const id = await session(page, 'A session drawn in the dark')
    await expect.poll(async () => {
      const entries = await (await page.request.get(`/api/sessions/${id}/transcript`)).json()
      return (entries as { direction: string }[]).some((e) => e.direction === 'response')
    }).toBe(true)
    // A session waiting on a question: the question card, its choices and the step that asked.
    const asking = await session(page, 'ask: Shall I update the description? | Yes | No')
    await expect.poll(async () => (await (await page.request.get(`/api/sessions/${asking}/questions`)).json()).length).toBe(1)
    for (const path of ['/', `/sessions/${id}`, `/sessions/${asking}`, '/settings/agents', '/settings/providers', '/settings/skills', '/settings/repositories', '/settings/secrets', '/settings/access', '/automation/schedules', '/automation/channels']) {
      await page.goto(`${path}?ui=new`)
      await expect(root(page)).toHaveClass(/seal-dark/)
      await expect(root(page)).toHaveCSS('background-color', 'rgb(11, 18, 32)')
      await expect(root(page)).toHaveCSS('color', 'rgb(230, 237, 247)')
      await expect(page.getByRole('main')).not.toContainText('Loading')
      await drawsDark(page)
    }
  })

  test('dialogs and panels draw with the dark tokens', async ({ page }) => {
    const id = await session(page, 'Dark dialogs')
    await page.goto(`/sessions/${id}?ui=new`)
    await page.getByRole('button', { name: 'Files', exact: true }).click()
    await expect(page.getByRole('complementary')).toBeVisible()
    await drawsDark(page)
    await page.setViewportSize({ width: 700, height: 900 })
    await page.getByRole('button', { name: 'Session list', exact: true }).click()
    const panel = page.getByRole('dialog', { name: 'Session list' })
    await expect(panel.getByRole('heading', { name: 'Sessions' })).toHaveCSS('color', 'rgb(230, 237, 247)')
    // The scrim is drawn once, by the design's own scrim; the browser adds no backdrop of its own.
    expect(await panel.evaluate((d) => getComputedStyle(d, '::backdrop').backgroundColor)).toBe('rgba(0, 0, 0, 0)')
    await drawsDark(page)
  })
})

test.describe('390 px phone', () => {
  test.use({ viewport: { width: 390, height: 844 } })

  test('the top bar fits: nothing in it runs past the right edge', async ({ page }) => {
    const id = await session(page, 'A phone width session')
    for (const path of [`/sessions/${id}`, '/settings/providers']) {
      await page.goto(`${path}?ui=new`)
      await expect(page.locator('.topbar .health')).toBeVisible()
      const out = await page.evaluate(() => {
        const width = document.documentElement.clientWidth
        return [...document.querySelectorAll('.topbar *')].flatMap((el) => {
          const r = el.getBoundingClientRect()
          return r.width > 0 && r.right > width + 1 ? [`${el.tagName}.${el.className} ends at ${Math.round(r.right)} of ${width}`] : []
        })
      })
      expect(out).toEqual([])
      // Under 800 px the whole page scrolls, and a session opens at its latest message: back at the top,
      // the health button is whole.
      const health = page.locator('.topbar .health')
      await expect(async () => {
        await health.scrollIntoViewIfNeeded()
        await expect(health).toBeInViewport({ ratio: 1, timeout: 500 })
      }).toPass()
    }
  })
})
