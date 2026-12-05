import { createFakePorts } from '../connection/fakePorts'
import { createHistoryWindow, HISTORY_WINDOWS, historyStart, parseHistoryWindow, withinWindow } from './history'

/** A local wall-clock time, as the person in front of this machine would name it. */
const local = (y: number, m: number, d: number, h = 0, min = 0) => new Date(y, m - 1, d, h, min).getTime()

/** The same instant, written the way the wire writes `lastActive`. */
const iso = (ms: number) => new Date(ms).toISOString()

it('reads a remembered window, and falls back to All for nothing or nonsense', () => {
  expect(parseHistoryWindow(null)).toBe('all')
  expect(parseHistoryWindow('')).toBe('all')
  expect(parseHistoryWindow('yesterday')).toBe('all')
  for (const w of HISTORY_WINDOWS) expect(parseHistoryWindow(w)).toBe(w)
})

it('offers the four windows narrowest first, All last', () => {
  expect(HISTORY_WINDOWS).toEqual(['today', 'week', 'month', 'all'])
})

it('remembers the choice in this browser, so it survives a reload', () => {
  const fake = createFakePorts()
  const first = createHistoryWindow(fake.ports.sharedStore)
  expect(first.get()).toBe('all')
  first.set('month')
  expect(first.get()).toBe('month')
  // A second store over the same storage is a fresh page load.
  expect(createHistoryWindow(fake.ports.sharedStore).get()).toBe('month')
})

it('today starts at local midnight', () => {
  expect(historyStart('today', local(2026, 11, 25, 15, 30))).toBe(local(2026, 11, 25))
})

it('the week starts at the most recent local Monday 00:00', () => {
  // A Wednesday walks back two days.
  expect(historyStart('week', local(2026, 11, 25, 15))).toBe(local(2026, 11, 23))
  // A Monday is its own start.
  expect(historyStart('week', local(2026, 11, 30, 9))).toBe(local(2026, 11, 30))
  // A Sunday belongs to the week that began six days ago, not to the one starting tomorrow.
  expect(historyStart('week', local(2026, 11, 29, 23))).toBe(local(2026, 11, 23))
})

it('the month starts at local midnight on the first', () => {
  expect(historyStart('month', local(2026, 11, 25, 15))).toBe(local(2026, 11, 1))
  expect(historyStart('month', local(2026, 11, 1, 0, 0))).toBe(local(2026, 11, 1))
})

it('all has no start, so it keeps everything', () => {
  expect(historyStart('all', local(2026, 11, 25, 15))).toBeNull()
  expect(withinWindow('all', local(2026, 11, 25, 15), iso(local(1999, 1, 1, 9)))).toBe(true)
  expect(withinWindow('all', local(2026, 11, 25, 15), 'not a time at all')).toBe(true)
})

it('a session is inside a window from its start, and outside one second before it', () => {
  const now = local(2026, 11, 25, 15)
  expect(withinWindow('today', now, iso(local(2026, 11, 25)))).toBe(true)
  expect(withinWindow('today', now, iso(local(2026, 11, 25) - 1000))).toBe(false)
  expect(withinWindow('week', now, iso(local(2026, 11, 23)))).toBe(true)
  expect(withinWindow('week', now, iso(local(2026, 11, 23) - 1000))).toBe(false)
  expect(withinWindow('month', now, iso(local(2026, 11, 1)))).toBe(true)
  expect(withinWindow('month', now, iso(local(2026, 11, 1) - 1000))).toBe(false)
})
