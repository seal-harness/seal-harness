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
  lastEntryId: '4', lastEntryAt: '2026-11-30T10:00:00Z', machine: 'local', mark: 'active', ...p,
})

const many = (prefix: string, n: number) => Array.from({ length: n }, (_, i) => s(`${prefix}${i}`))

const lists: Lists = {
  tabSessions: many('tab', 6), recentSessions: many('idle', 14),
  workingSessionIds: [], needsYouSessionIds: [],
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

/** Whether the element is drawn inside the visible part of the list. */
function inView(el: HTMLElement): boolean {
  const view = scroller().getBoundingClientRect()
  const r = el.getBoundingClientRect()
  return r.top >= view.top - 1 && r.bottom <= Math.min(view.bottom, document.documentElement.clientHeight) + 1
}

const frames = async (n: number) => { for (let i = 0; i < n; i++) await frame() }

afterEach(() => cleanup())

describe('a list longer than the window', () => {
  it('beside the page: the wheel over the footer scrolls the sessions', async () => {
    await page.viewport(1280, 720)
    mount()
    expect(scroller().scrollHeight).toBeGreaterThan(scroller().clientHeight)
    const foot = document.querySelector<HTMLElement>('.rail-foot')!
    await userEvent.wheel(foot, { delta: { y: 400 }, times: 10 })
    await frames(10)
    expect(scroller().scrollTop).toBeGreaterThan(0)
    expect(rail().getBoundingClientRect().bottom).toBeLessThanOrEqual(720)
  })

  it('over the page in a narrow window: the same', async () => {
    await page.viewport(900, 700)
    mount({ narrow: true, railOpen: true })
    const foot = document.querySelector<HTMLElement>('.rail-foot')!
    await userEvent.wheel(foot, { delta: { y: 400 }, times: 10 })
    await frames(10)
    expect(scroller().scrollTop).toBeGreaterThan(0)
  })
})

describe('rows and headings', () => {
  const tab = (index: number, sessionId: string) => ({ index, kind: 'session', label: null, status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
  const marked: Lists = { ...lists, tabs: [tab(1, 'tab0'), tab(2, 'tab1')] }
  const unreadOne: Unread = { get: () => 1, subscribe: () => () => {}, isUnread: (x) => x.id === 'tab1' }

  it('a row with details is at most 48 px high, also with a reply count and a tab character on it', async () => {
    await page.viewport(1280, 720)
    mount({}, marked, unreadOne, { tab1: 3 })
    await frame()
    const rows = [...document.querySelectorAll<HTMLElement>('.rail-scroll .srow[data-session-id]')]
    const heights = new Set(rows.map((r) => Math.round(r.getBoundingClientRect().height)))
    expect(document.querySelector('.rail-scroll .srow-count')).not.toBeNull()
    expect(document.querySelector('.rail-scroll .srow-tab')).not.toBeNull()
    // Every row the same height, whatever marks it carries.
    expect(heights.size).toBe(1)
    expect([...heights][0]).toBeLessThanOrEqual(48)
  })

  it('a section heading is set apart from the rows: bolder than a row\'s title, with a rule above', async () => {
    await page.viewport(1280, 720)
    mount()
    await frame()
    const heading = [...document.querySelectorAll<HTMLElement>('.rail-group')].find((h) => /Recent/.test(h.textContent ?? ''))!
    const title = document.querySelector<HTMLElement>('.srow-title')!
    const h = getComputedStyle(heading)
    expect(Number(h.fontWeight)).toBeGreaterThan(Number(getComputedStyle(title).fontWeight))
    expect(parseFloat(h.borderTopWidth)).toBeGreaterThanOrEqual(1)
  })
})

// --- U8: the row split's geometry, and the two other .srow consumers ---------

describe('the split row', () => {
  const tab = (index: number, sessionId: string) => ({ index, kind: 'session', label: null, status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
  // A row carrying BOTH a reply count and a tab badge: the case the rejected
  // "control before the whole column" layout fails.
  const both: Lists = { ...lists, tabs: [tab(1, 'tab0')] }
  const unreadTab0: Unread = { get: () => 1, subscribe: () => () => {}, isUnread: (x) => x.id === 'tab0' }

  // The operator moved the control from the LEFT of the age to the RIGHT of it.
  // The bound is still "one column gap", so a control that drifted a badge
  // width away (or to the other side) fails it.
  it('the control is immediately right of the age, on a row with a reply count AND a tab badge', async () => {
    await page.viewport(1280, 720)
    mount({}, both, unreadTab0, { tab0: 3 })
    await frame()
    const row = document.querySelector<HTMLElement>('[data-session-id="tab0"]')!
    const control = row.querySelector<HTMLElement>('.srow-mark-btn')!
    const age = row.querySelector<HTMLElement>('.srow-age')!
    const c = control.getBoundingClientRect()
    const a = age.getBoundingClientRect()
    expect(c.left - a.right).toBeLessThanOrEqual(8)
    expect(c.left - a.right).toBeGreaterThanOrEqual(0)
    // And vertically inside the age's line box, so they share a baseline.
    const mid = c.top + c.height / 2
    expect(mid).toBeGreaterThanOrEqual(a.top)
    expect(mid).toBeLessThanOrEqual(a.bottom)
  })

  it('the age, the reply count and the tab badge keep their places relative to the right edge', async () => {
    await page.viewport(1280, 720)
    mount({}, both, unreadTab0, { tab0: 3 })
    await frame()
    const row = document.querySelector<HTMLElement>('[data-session-id="tab0"]')!
    const right = row.getBoundingClientRect().right
    const age = row.querySelector<HTMLElement>('.srow-age')!
    const count = row.querySelector<HTMLElement>('.srow-count')!
    const badge = row.querySelector<HTMLElement>('.srow-tab')!
    const control = row.querySelector<HTMLElement>('.srow-mark-btn')!
    // Age on its own line above the marks, and the marks flush to the row's
    // right edge with the count to the left of the badge (its documented place).
    expect(age.getBoundingClientRect().bottom).toBeLessThanOrEqual(count.getBoundingClientRect().top + 2)
    expect(right - badge.getBoundingClientRect().right).toBeLessThanOrEqual(12)
    expect(count.getBoundingClientRect().right).toBeLessThanOrEqual(badge.getBoundingClientRect().left)
    // The CONTROL is now the rightmost thing in the age's line, so the age sits
    // one control width further left than it used to. That is the consequence
    // of the move, asserted rather than left to be discovered.
    expect(control.getBoundingClientRect().right).toBeGreaterThan(age.getBoundingClientRect().right)
  })

  it('no point inside the row is a dead zone: its edges hit an anchor', async () => {
    await page.viewport(1280, 720)
    mount({}, both, unreadTab0, { tab0: 3 })
    await frame()
    const row = document.querySelector<HTMLElement>('[data-session-id="tab0"]')!
    const r = row.getBoundingClientRect()
    const points: [number, number][] = [
      [r.left + 2, r.top + 2], [r.left + 2, r.bottom - 2], [r.left + 2, r.top + r.height / 2],
      [r.right - 2, r.top + 2], [r.right - 2, r.bottom - 2],
    ]
    for (const [x, y] of points) {
      const hit = document.elementFromPoint(x, y)
      expect(hit?.closest('a')).not.toBeNull()
    }
  })

  // Plan Gate finding 84: .seal a would otherwise make every rail title
  // accent-coloured and underlined.
  it("the title keeps the row's colour and decoration", async () => {
    await page.viewport(1280, 720)
    mount()
    await frame()
    const main = document.querySelector<HTMLElement>('a.srow-main')!
    const title = main.querySelector<HTMLElement>('.srow-title')!
    const rowStyle = getComputedStyle(document.querySelector<HTMLElement>('div.srow[data-session-id]')!)
    // .seal a would otherwise give both the accent colour and an underline.
    expect(getComputedStyle(main).textDecorationLine).toBe('none')
    expect(getComputedStyle(title).textDecorationLine).toBe('none')
    // The anchors re-declare color:inherit, so the row's text colour reaches
    // the title rather than the link accent.
    expect(getComputedStyle(main).color).toBe(rowStyle.color)
    expect(getComputedStyle(title).color).toBe(rowStyle.color)
  })

  // Plan Gate finding 73: the other consumer of <button class="srow"> (the
  // row-details chooser) relies on the very padding/gap that moved onto the
  // anchors.
  it('the other .srow button keeps its padding and gap', async () => {
    await page.viewport(1280, 720)
    mount()
    await frame()
    const otherBtn = [...document.querySelectorAll<HTMLElement>('button.srow')]
      .find((b) => /Row details/.test(b.textContent ?? ''))
    expect(otherBtn).toBeTruthy()
    const s = getComputedStyle(otherBtn!)
    expect(s.paddingLeft).toBe('8px')
    expect(s.paddingTop).toBe('5px')
    expect(s.rowGap || s.gap).toBe('8px')
    // And a session row's anchors carry that padding instead of the wrapper.
    const wrapper = document.querySelector<HTMLElement>('div.srow[data-session-id]')!
    expect(getComputedStyle(wrapper).paddingLeft).toBe('0px')
    expect(getComputedStyle(wrapper.querySelector('a.srow-main')!).paddingLeft).toBe('8px')
  })

  it('the menu is inside the scroller at the first and the last row', async () => {
    await page.viewport(1280, 720)
    mount()
    await frame()
    const rows = [...document.querySelectorAll<HTMLElement>('.rail-scroll .srow[data-session-id]')]
    const heads = [...document.querySelectorAll<HTMLElement>('.rail-group')]
      .filter((h) => h.textContent?.startsWith('Active tabs'))
    expect(heads).toHaveLength(1)
    // The Active-tabs and On hold rows are the ones that carry the control;
    // check the first and the last of them.
    const withControl = rows.filter((r) => r.querySelector('.srow-mark-btn'))
    expect(withControl.length).toBeGreaterThan(1)
    const first = withControl[0]!
    const last = withControl[withControl.length - 1]!
    for (const row of [first, last]) {
      const btn = row.querySelector<HTMLElement>('.srow-mark-btn')!
      await userEvent.click(btn)
      await frame()
      const panel = row.querySelector<HTMLElement>('.srow-mark-panel')
      expect(panel).not.toBeNull()
      expect(inView(panel!)).toBe(true)
      await userEvent.keyboard('{Escape}')
      await frame()
    }
  })
})

// --- the operator's two polish notes ----------------------------------------

describe('the rail reads as one list', () => {
  it('the mark control is a bare glyph: no border, no pill', async () => {
    await page.viewport(1280, 720)
    mount()
    await frame()
    const btn = document.querySelector<HTMLElement>('.srow-mark-btn')!
    const s = getComputedStyle(btn)
    // The pill was dropped: it sat directly above the tab badge and read as a
    // second badge. border-style is `none` (not just a zero width) so no rule
    // can reintroduce a hairline by widening it.
    expect(s.borderTopStyle).toBe('none')
    expect(s.backgroundColor).toBe('rgba(0, 0, 0, 0)')
    // The 24 px tap target survives: it is the reachable area on touch, and it
    // keeps the row's edges inside an anchor.
    expect(btn.getBoundingClientRect().width).toBeGreaterThanOrEqual(24)
  })

  it('a collapsible heading matches the headings that are not buttons', async () => {
    await page.viewport(1280, 720)
    const tab = (index: number, sessionId: string) =>
      ({ index, kind: 'harness', label: 'hx', status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
    const l: Lists = {
      // A row in EACH group under test: Group renders nothing when empty, and
      // On hold must not be the first child of the scroller — the first heading
      // legitimately has no rule above it, which would make the comparison
      // apples-to-oranges.
      tabSessions: [s('a')], recentSessions: [s('h', { mark: 'on_hold' } as Partial<SessionInfo>), s('r', { mark: 'done' } as Partial<SessionInfo>)],
      workingSessionIds: [], needsYouSessionIds: [], tabs: [tab(2, 'hx')],
    }
    mount({}, l)
    await frame()
    const heads = [...document.querySelectorAll<HTMLElement>('.rail-group')]
    const onHold = heads.find((h) => h.textContent?.includes('On hold'))!
    const recent = heads.find((h) => h.textContent?.includes('Recent'))!
    // On hold is a <button>, Recent a <div>; the UA button chrome must be gone
    // or the two headings look like different kinds of thing.
    expect(onHold.tagName).toBe('BUTTON')
    expect(recent.tagName).toBe('DIV')
    const a = getComputedStyle(onHold)
    const b = getComputedStyle(recent)
    // No UA box: the only border is the rule above the heading, matching the
    // div headings. Bottom/left/right must be bare.
    expect(a.borderBottomStyle).toBe('none')
    expect(a.borderLeftStyle).toBe('none')
    expect(a.borderRightStyle).toBe('none')
    expect(a.borderTopStyle).toBe(b.borderTopStyle)
    expect(a.backgroundColor).toBe(b.backgroundColor === 'rgba(0, 0, 0, 0)' ? b.backgroundColor : 'rgba(0, 0, 0, 0)')
    // Same type treatment as a plain heading.
    expect(a.fontSize).toBe(b.fontSize)
    expect(a.fontWeight).toBe(b.fontWeight)
    expect(a.textTransform).toBe(b.textTransform)
    expect(a.letterSpacing).toBe(b.letterSpacing)
    // And the rule above it, which a div heading has.
    expect(parseFloat(a.borderTopWidth)).toBe(parseFloat(b.borderTopWidth))
  })
})

// --- choosing a mark is not visiting the session ----------------------------

/**
 * jsdom calls `navigate()` itself, so it cannot tell whether the BROWSER also
 * followed the anchor: a click inside an `<a href>` navigates the document
 * unless something cancels the default action, and only a real browser does
 * that. These assert the ADDRESS, which is the behaviour the person sees.
 *
 * A regression here does not merely fail the assertion — it leaves the page, and
 * the test iframe reports that it cannot reconnect. That failure is loud and
 * unmistakable, which is the point: the click must not be the link's.
 */
describe('marking a session does not visit it', () => {
  it('opening the status menu on a row leaves the page where it was', async () => {
    await page.viewport(1280, 720)
    mount()
    await frame()
    const before = window.location.pathname
    const btn = document.querySelector<HTMLElement>('[data-session-id="tab1"] .srow-mark-btn')!
    await userEvent.click(btn)
    await frame()
    expect(window.location.pathname).toBe(before)
    expect(document.querySelector('[data-session-id="tab1"] .srow-mark-panel')).not.toBeNull()
  })

  it('choosing Done leaves the page where it was', async () => {
    await page.viewport(1280, 720)
    mount()
    await frame()
    const before = window.location.pathname
    const btn = document.querySelector<HTMLElement>('[data-session-id="tab1"] .srow-mark-btn')!
    await userEvent.click(btn)
    await frame()
    const item = [...document.querySelectorAll<HTMLElement>('.srow-mark-item')]
      .find((b) => b.textContent === 'Done')!
    await userEvent.click(item)
    await frame()
    expect(window.location.pathname).toBe(before)
  })

  /** An On hold row carries the same control as an Active tabs row, and the
   * menu it opens is the same panel minus On hold. Clicking it must not visit
   * the session, just as on an Active tabs row. */
  it('an On hold row opens its own menu, offering Done and Abandoned only, and does not visit the session', async () => {
    await page.viewport(1280, 720)
    const l: Lists = { ...lists, tabs: [], tabSessions: [], recentSessions: [s('hold1', { mark: 'on_hold' })] }
    mount({}, l)
    await frame()
    const before = window.location.pathname
    const btn = document.querySelector<HTMLElement>('[data-session-id="hold1"] .srow-mark-btn')!
    expect(btn).not.toBeNull()
    await userEvent.click(btn)
    await frame()
    const panel = document.querySelector<HTMLElement>('[data-session-id="hold1"] .srow-mark-panel')!
    expect(panel).not.toBeNull()
    expect([...panel.querySelectorAll('.srow-mark-item')].map((b) => b.textContent)).toEqual(['Done', 'Abandoned'])
    expect(window.location.pathname).toBe(before)
  })

  /** The exception is the CONTROL, not the whole row: clicking the title is still
   * the link's own click, and it still goes to the session. */
  it('clicking the row title still goes to the session', async () => {
    await page.viewport(1280, 720)
    mount()
    await frame()
    const title = document.querySelector<HTMLElement>('[data-session-id="tab1"] a.srow-main')!
    await userEvent.click(title)
    await frame()
    expect(window.location.pathname).toBe('/sessions/tab1')
  })
})

// --- a mark never moves the list --------------------------------------------

const longLists: Lists = {
  tabSessions: many('tab', 12),
  recentSessions: many('idle', 20),
  workingSessionIds: [], needsYouSessionIds: [],
}

const markRows = () => [...document.querySelectorAll<HTMLElement>('.rail-scroll .srow[data-session-id]')]
  .filter((r) => r.querySelector('.srow-mark-btn'))

/** The first row carrying the control that the person can actually see. */
function visibleRow(): HTMLElement {
  const view = scroller().getBoundingClientRect()
  const row = markRows().find((r) => {
    const b = r.getBoundingClientRect()
    return b.top >= view.top && b.bottom <= Math.min(view.bottom, document.documentElement.clientHeight)
  })
  expect(row).toBeTruthy()
  return row!
}

const mark = async (row: HTMLElement, item: string) => {
  await userEvent.click(row.querySelector<HTMLElement>('.srow-mark-btn')!)
  await frame()
  const label = [...document.querySelectorAll<HTMLElement>('.srow-mark-item')].find((b) => b.textContent === item)!
  await userEvent.click(label)
  await frames(4)
}

/** A row moving to a section that is off screen just disappears: the list
 * stays exactly where the person left it, at the top, the middle or the end. */
describe('choosing a mark leaves the list where it was', () => {
  for (const item of ['On hold', 'Done', 'Abandoned']) {
    it(`${item}: from the top of the list, the row goes off screen and the list does not move`, async () => {
      await page.viewport(1280, 720)
      mount({}, longLists)
      await frame()
      expect(scroller().scrollHeight).toBeGreaterThan(scroller().clientHeight)
      scroller().scrollTop = 0
      await frame()
      const row = visibleRow()
      const id = row.dataset.sessionId
      await mark(row, item)
      expect(scroller().scrollTop).toBe(0)
      const moved = document.querySelector<HTMLElement>(`[data-session-id="${id}"]`)!
      expect(moved).not.toBeNull()
      // It went below the visible part, and nothing scrolled to show it.
      expect(moved.getBoundingClientRect().top).toBeGreaterThan(scroller().getBoundingClientRect().bottom)
      // Focus still followed the row (design §6.2) without scrolling to it.
      expect(document.activeElement).toBe(moved.querySelector('.srow-main'))
    })
  }

  it('from the middle of the list, the list stays where it was', async () => {
    await page.viewport(1280, 720)
    mount({}, longLists)
    await frame()
    scroller().scrollTop = 240
    await frame()
    const before = scroller().scrollTop
    expect(before).toBe(240)
    await mark(visibleRow(), 'Done')
    expect(scroller().scrollTop).toBe(before)
  })

  it('from the last row of Active tabs, the list stays where it was', async () => {
    await page.viewport(1280, 720)
    mount({}, longLists)
    await frame()
    const rows = markRows()
    const last = rows[rows.length - 1]!
    // Bring the last row of Active tabs to the top of the list, so the row
    // below it is in another section and the row marked is far down the list.
    scroller().scrollTop += last.getBoundingClientRect().top - scroller().getBoundingClientRect().top
    await frame()
    const before = scroller().scrollTop
    expect(before).toBeGreaterThan(100)
    await mark(visibleRow(), 'Done')
    expect(scroller().scrollTop).toBe(before)
  })
})
