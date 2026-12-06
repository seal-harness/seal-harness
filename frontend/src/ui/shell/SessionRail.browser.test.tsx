import { afterEach, describe, expect, it } from 'vitest'
import { page, userEvent } from 'vitest/browser'
import { cleanup, render } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createStore } from '../../core/store'
import type { Unread } from '../../core/sessions/unread'
import type { Lists, SessionInfo } from '../../core/wire/session'
import { PortsProvider } from '../bind/core'
import { LayoutContext, type Layout } from './layout'
import { SessionRail } from './SessionRail'
import '../../styles/fonts.css'
import '../../styles/seal.css'
import '../../styles/app.css'

const s = (id: string, p: Partial<SessionInfo> = {}): SessionInfo => ({
  id, agent: 'reviewer', model: 'llama3', runtime: 'session:ollama', channel: null, channelUserId: null, repoUrl: 'https://github.com/acme/widgets.git',
  description: `Session ${id}`, autoSummary: null, firstMessageSnippet: null,
  createdAt: '2026-11-30T10:00:00Z', lastActive: '2026-11-30T10:00:00Z', tokensUsed: null, tokensTotal: null,
  lastEntryId: '4', lastEntryAt: '2026-11-30T10:00:00Z', machine: 'local', ...p,
})

const many = (prefix: string, n: number) => Array.from({ length: n }, (_, i) => s(`${prefix}${i}`))

// The rail groups from `statusSections`; `recentSessions`/`archivedSessions` are
// still carried because the previous app reads them, but the rail ignores them.
const activeRows = many('act', 14)
const doneRows = many('done', 12).map((x) => ({ ...x, sessionStatus: 'done' as const }))
const lists: Lists = {
  tabSessions: [], recentSessions: activeRows, archivedSessions: [],
  workingSessionIds: [], needsYouSessionIds: [],
  statusSections: [
    { status: 'active', sessions: activeRows },
    { status: 'done', sessions: doneRows },
  ],
}

const NO_UNREAD: Unread = { get: () => 0, subscribe: () => () => {}, isUnread: () => false }

function mount(layout: Partial<Layout> = {}, shown: Lists = lists, unread: Unread = NO_UNREAD, counts: Record<string, number> = {}) {
  const value: Layout = { narrow: false, slim: false, railOpen: false, showRail: () => undefined, hideRail: () => undefined, ...layout }
  render(
    <PortsProvider ports={createFakePorts().ports}>
      <LayoutContext.Provider value={value}>
        <div className="seal-app seal seal-light app" style={{ height: '100vh' }}>
          <div className="topbar" />
          <div className="body">
            <SessionRail lists={shown} unread={unread} counts={createStore<Readonly<Record<string, number>>>(counts)} now={Date.parse('2026-11-30T10:05:00Z')} />
            <main className="main" />
          </div>
        </div>
      </LayoutContext.Provider>
    </PortsProvider>,
  )
}

const frame = () => new Promise((r) => requestAnimationFrame(() => r(undefined)))

const rail = () => document.querySelector<HTMLElement>('nav.rail')!
const scroller = () => document.querySelector<HTMLElement>('.rail-scroll')!
const doneRow = (n: number) => [...document.querySelectorAll<HTMLElement>('.srow')].find((r) => r.querySelector('.srow-title')?.textContent === `Session done${n}`)!

/** Whether the element is drawn inside the visible part of the list. */
function inView(el: HTMLElement): boolean {
  const view = scroller().getBoundingClientRect()
  const r = el.getBoundingClientRect()
  return r.top >= view.top - 1 && r.bottom <= Math.min(view.bottom, document.documentElement.clientHeight) + 1
}

/**
 * Opens the Done fold with a click, then scrolls with the wheel where the
 * pointer is: on the fold header, which stays put in the list.
 */
async function openDoneAndScroll() {
  const toggle = page.getByRole('button', { name: /^Done \(12\)/ })
  // Expanding a fold scrolls its heading to the top (the effect the rail keeps
  // from the old Archived button), so the first row is in view by construction.
  await userEvent.click(toggle)
  await frames(3)
  const firstShown = inView(doneRow(0))
  await userEvent.wheel(toggle, { delta: { y: 400 }, times: 10 })
  await frames(10)
  return { firstShown, lastShown: inView(doneRow(11)) }
}

const frames = async (n: number) => { for (let i = 0; i < n; i++) await frame() }

afterEach(() => cleanup())

describe('opening Done in a list longer than the window', () => {
  it('beside the page: shows the done sessions, and the wheel over the header scrolls down to the last', async () => {
    await page.viewport(1280, 720)
    mount()
    expect(scroller().scrollHeight).toBeGreaterThan(scroller().clientHeight)
    expect(await openDoneAndScroll()).toEqual({ firstShown: true, lastShown: true })
    expect(rail().getBoundingClientRect().bottom).toBeLessThanOrEqual(720)
  })

  it('over the page in a narrow window: the same', async () => {
    await page.viewport(900, 700)
    mount({ narrow: true, railOpen: true })
    expect(await openDoneAndScroll()).toEqual({ firstShown: true, lastShown: true })
  })
})

describe('rows and headings', () => {
  const tab = (index: number, sessionId: string) => ({ index, kind: 'session', label: null, status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
  // tab1 is unread and carries a tab badge; both rows must be in the projection
  // the rail groups from, or nothing renders and the assertions below are empty.
  const markedRows = [s('tab0'), s('tab1')]
  const marked: Lists = {
    ...lists, tabSessions: markedRows, recentSessions: markedRows, tabs: [tab(1, 'tab0'), tab(2, 'tab1')],
    statusSections: [{ status: 'active', sessions: markedRows }],
  }
  const unreadOne: Unread = { get: () => 1, subscribe: () => () => {}, isUnread: (x) => x.id === 'tab1' }

  it('a row with details is at most 48 px high, also with a reply count and a tab character on it', async () => {
    await page.viewport(1280, 720)
    mount({}, marked, unreadOne, { tab1: 3 })
    await frame()
    const rows = [...document.querySelectorAll<HTMLElement>('.rail-scroll .srow')]
    const heights = new Set(rows.map((r) => Math.round(r.getBoundingClientRect().height)))
    expect(document.querySelector('.rail-scroll .srow-count')).not.toBeNull()
    expect(document.querySelector('.rail-scroll .srow-tab')).not.toBeNull()
    // Every row the same height, whatever marks it carries.
    expect(heights.size).toBe(1)
    expect([...heights][0]).toBeLessThanOrEqual(48)
  })

  // Requirement 3's hover half, which is only observable with real layout: the
  // trigger is invisible at rest but still in the tab order, and paints on row
  // hover. `display: none` would pass a "not visible" assertion while stranding
  // every keyboard user, so the tab-order half is asserted too.
  it('the status trigger is invisible at rest, in the tab order, and paints on row hover', async () => {
    await page.viewport(1280, 720)
    mount()
    await frame()
    const trigger = document.querySelector<HTMLElement>('.rail-scroll .srow-wrap .parking-trigger')!
    // Park the pointer away from every row first: the previous test leaves it
    // hovering one, and :hover is real state in a real browser.
    await userEvent.unhover(document.body)
    await frames(2)
    expect(getComputedStyle(trigger.closest('.srow-wrap-end')!).opacity).toBe('0')
    // Not `display: none`, so it is reachable by Tab.
    expect(getComputedStyle(trigger).display).not.toBe('none')
    const wrap = trigger.closest('.srow-wrap')!
    await userEvent.hover(wrap)
    await frames(2)
    expect(getComputedStyle(trigger.closest('.srow-wrap-end')!).opacity).toBe('1')
  })

  it('a section heading is set apart from the rows: bolder than a row\'s title, with a rule above', async () => {
    await page.viewport(1280, 720)
    mount()
    await frame()
    // A FOLD heading, not the first in the list: the rail's first group has no
    // rule above it by design (`seal.css:198`), so measuring that one would
    // assert the opposite of the styling.
    const heading = [...document.querySelectorAll<HTMLElement>('.rail-group')].find((h) => (h.textContent ?? '').startsWith('Done'))!
    expect(heading).toBeDefined()
    const title = document.querySelector<HTMLElement>('.srow-title')!
    const h = getComputedStyle(heading)
    expect(Number(h.fontWeight)).toBeGreaterThan(Number(getComputedStyle(title).fontWeight))
    expect(parseFloat(h.borderTopWidth)).toBeGreaterThanOrEqual(1)
  })
})
