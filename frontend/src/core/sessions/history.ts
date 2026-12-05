/**
 * How much history the session list shows: Today, this week, this month, or
 * all of it. The choice is kept in this browser, across tabs and restarts, and
 * defaults to All — so nothing changes for anyone who does not touch it.
 *
 * Which timestamp: `lastActive` and nothing else. It is the only field meaning
 * "when something last happened here", it is what the rail already sorts by,
 * and it is what the age pill shows — so the window and the visible ordering
 * agree. (`lastEntryAt` is null for a session with no entries and `createdAt`
 * never moves; either would contradict the label a person reads.)
 *
 * Boundaries are LOCAL: "Today" starts at local midnight, "This week" at the
 * most recent local Monday 00:00, "This month" at local midnight on the 1st.
 * `lastActive` is an instant (ISO-8601), so the comparison is instant against
 * local boundary — which is what a person means by "today" on this machine.
 */

import type { SharedKeyValuePort } from '../ports'
import { createStore, type WritableStore } from '../store'

export type HistoryWindow = 'today' | 'week' | 'month' | 'all'

/** The windows in the order the control offers them: narrowest first, All last. */
export const HISTORY_WINDOWS: readonly HistoryWindow[] = ['today', 'week', 'month', 'all']

/** What each window is called in the control. */
export const HISTORY_WINDOW_LABELS: Record<HistoryWindow, string> = {
  today: 'Today',
  week: 'This week',
  month: 'This month',
  all: 'All',
}

/** Where the choice is kept: this browser, every tab, across restarts. */
export const HISTORY_WINDOW_KEY = 'history-window'

const isWindow = (v: unknown): v is HistoryWindow => typeof v === 'string' && (HISTORY_WINDOWS as readonly string[]).includes(v)

/** A remembered window; All when there is none or it is anything else. */
export function parseHistoryWindow(raw: string | null): HistoryWindow {
  return isWindow(raw) ? raw : 'all'
}

/**
 * When a window starts, as an instant; `null` for All, which is the identity.
 *
 * Local fields, so "today" means today where the person is, not where the
 * server is. `getDay()` is 0 for Sunday, so walking back to Monday must treat
 * Sunday as six days behind, not one ahead: `(day + 6) % 7` is Monday's offset
 * (Monday 0, Sunday 6) with no special case.
 */
export function historyStart(w: HistoryWindow, now: number): number | null {
  if (w === 'all') return null
  const d = new Date(now)
  d.setHours(0, 0, 0, 0)
  if (w === 'today') return d.getTime()
  if (w === 'week') {
    d.setDate(d.getDate() - ((d.getDay() + 6) % 7))
    return d.getTime()
  }
  d.setDate(1)
  return d.getTime()
}

/**
 * Whether a session's last activity falls inside the window. A session exactly
 * at the boundary is in it; everything older is out. All keeps everything,
 * however broken its timestamp.
 */
export function withinWindow(w: HistoryWindow, now: number, lastActive: string): boolean {
  const start = historyStart(w, now)
  if (start === null) return true
  return Date.parse(lastActive) >= start
}

/** The choice for this browser: read once, kept on every change. */
export function createHistoryWindow(storage: SharedKeyValuePort): WritableStore<HistoryWindow> {
  const store = createStore<HistoryWindow>(parseHistoryWindow(storage.get(HISTORY_WINDOW_KEY)))
  const set = (w: HistoryWindow) => {
    try { storage.set(HISTORY_WINDOW_KEY, w) } catch { /* kept for this page only */ }
    store.set(w)
  }
  // Another tab of this browser changing it changes it here too, so the two
  // tabs do not disagree about what the list shows.
  storage.onChange((key) => {
    if (key === null || key === HISTORY_WINDOW_KEY) store.set(parseHistoryWindow(storage.get(HISTORY_WINDOW_KEY)))
  })
  return { get: store.get, subscribe: store.subscribe, set, update: (fn) => set(fn(store.get())) }
}
