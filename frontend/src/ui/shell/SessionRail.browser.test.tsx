import { afterEach, describe, expect, it } from 'vitest'
import { page, userEvent } from 'vitest/browser'
import { cleanup, render } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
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

const lists: Lists = {
  tabSessions: many('tab', 6), recentSessions: many('idle', 14), archivedSessions: many('arch', 12),
  workingSessionIds: [], needsYouSessionIds: [],
}

const NO_UNREAD: Unread = { get: () => 0, subscribe: () => () => {}, isUnread: () => false }

function mount(layout: Partial<Layout> = {}) {
  const value: Layout = { narrow: false, slim: false, railOpen: false, showRail: () => undefined, hideRail: () => undefined, ...layout }
  render(
    <PortsProvider ports={createFakePorts().ports}>
      <LayoutContext.Provider value={value}>
        <div className="seal-app seal seal-light app" style={{ height: '100vh' }}>
          <div className="topbar" />
          <div className="body">
            <SessionRail lists={lists} unread={NO_UNREAD} now={Date.parse('2026-11-30T10:05:00Z')} />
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
const archivedRow = (n: number) => [...document.querySelectorAll<HTMLElement>('.srow')].find((r) => r.querySelector('.srow-title')?.textContent === `Session arch${n}`)!

/** Whether the element is drawn inside the visible part of the list. */
function inView(el: HTMLElement): boolean {
  const view = scroller().getBoundingClientRect()
  const r = el.getBoundingClientRect()
  return r.top >= view.top - 1 && r.bottom <= Math.min(view.bottom, document.documentElement.clientHeight) + 1
}

/**
 * Opens Archived with a click, then scrolls with the wheel where the pointer
 * is: on the Archived button, which stays put below the list.
 */
async function openArchivedAndScroll() {
  const toggle = page.getByRole('button', { name: /^Archived \(12\)/ })
  await userEvent.click(toggle)
  await frame()
  const firstShown = inView(archivedRow(0))
  await userEvent.wheel(toggle, { delta: { y: 400 }, times: 10 })
  await frames(10)
  return { firstShown, lastShown: inView(archivedRow(11)) }
}

const frames = async (n: number) => { for (let i = 0; i < n; i++) await frame() }

afterEach(() => cleanup())

describe('opening Archived in a list longer than the window', () => {
  it('beside the page: shows the archived sessions, and the wheel over the button scrolls down to the last', async () => {
    await page.viewport(1280, 720)
    mount()
    expect(scroller().scrollHeight).toBeGreaterThan(scroller().clientHeight * 2)
    expect(await openArchivedAndScroll()).toEqual({ firstShown: true, lastShown: true })
    expect(rail().getBoundingClientRect().bottom).toBeLessThanOrEqual(720)
  })

  it('over the page in a narrow window: the same', async () => {
    await page.viewport(900, 700)
    mount({ narrow: true, railOpen: true })
    expect(await openArchivedAndScroll()).toEqual({ firstShown: true, lastShown: true })
  })
})
