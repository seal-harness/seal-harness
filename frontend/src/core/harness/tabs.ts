import type { Route } from '../routes'
import { findSession, sessionTitle, type Lists, type OpenTab } from '../wire/session'

/**
 * The tabs the Harnesses group lists: harnesses, and tabs with no session
 * (a raw shell). A tab showing a session is listed as that session instead.
 */
export function harnessTabs(l: Lists): OpenTab[] {
  return (l.tabs ?? []).filter((t) => t.kind === 'harness' || t.sessionId === null)
}

/** The harness died (`exited`, its window still there) or lost its window (`orphaned`). */
export function isDead(t: OpenTab): boolean {
  return t.status === 'exited' || t.status === 'orphaned'
}

/** The status as a person reads it; a word Seal doesn't know yet is shown as sent. */
export function statusText(t: OpenTab): string {
  switch (t.status) {
    case 'running': return 'Running'
    case 'idle': return 'Idle'
    case 'exited': return 'Exited'
    case 'orphaned': return 'Orphaned'
    default: return t.status
  }
}

/** A raw shell tab, not a harness running an agent. */
export function isRawShell(t: OpenTab): boolean {
  return t.kind.startsWith('shell')
}

/** Seal took over a window it did not start: it can be released, and destroying it needs a second yes. */
export function isAdopted(t: OpenTab): boolean {
  return t.origin === 'adopted'
}

/** The tab's name: its session's title, else the harness's own name. Never blank. */
export function tabTitle(t: OpenTab, l: Lists | undefined): string {
  const s = t.sessionId && l ? findSession(l, t.sessionId) : undefined
  if (s) return sessionTitle(s)
  return t.label || (isRawShell(t) ? 'Shell' : 'Unnamed harness')
}

/** What tells one tab from another while indexes move: Seal renumbers the tabs after one closes. */
export type TabIdentity = { kind: string; label: string | null; sessionId: string | null }

export const identityOf = (t: OpenTab): TabIdentity => ({ kind: t.kind, label: t.label, sessionId: t.sessionId })

const same = (t: OpenTab, id: TabIdentity) => t.kind === id.kind && t.label === id.label && t.sessionId === id.sessionId

/**
 * Where the tab first seen at `index` is now: its index, or null when it is
 * gone. With nothing seen yet, the tab at `index` is the one.
 */
export function followTab(tabs: OpenTab[], index: number, seen: TabIdentity | null): OpenTab | null {
  const here = tabs.find((t) => t.index === index)
  if (!seen) return here ?? null
  if (here && same(here, seen)) return here
  return tabs.find((t) => same(t, seen)) ?? null
}

/**
 * Where an old `/tab/<n>` address leads now: the tab's session, its harness
 * page, or the start page when no such tab is open.
 */
export function tabDestination(tabs: OpenTab[], index: number): Route {
  const t = tabs.find((x) => x.index === index)
  if (!t) return { page: 'start' }
  if (t.sessionId && t.kind !== 'harness') return { page: 'session', id: t.sessionId }
  return { page: 'harness', index: t.index }
}

/** The group opens again when a new harness appears, so it is never hidden behind a closed group. */
export function stillOpen(open: boolean, before: number, now: number): boolean {
  return now > before ? true : open
}

/**
 * The id a chat channel (Telegram, Signal) uses for the tab at `index`: one
 * character `0-9a-z` for the first 36 (as the gateway numbers its tab slots),
 * then two characters of which at least one is a digit — `10`..`z9` — so a
 * tab id can never be mistaken for a `/command`. Null for an index outside
 * the addressable range (0..655).
 */
export function tabChar(index: number): string | null {
  if (!Number.isInteger(index) || index < 0 || index > 655) return null
  const alphabet = '0123456789abcdefghijklmnopqrstuvwxyz'
  if (index < 36) return alphabet[index]!
  const m = index - 36
  // First character a digit (36 choices of second), else the second one a
  // digit (10 choices, first is one of 26 letters). Mirrors tabIndexToText.
  const [a, b] = m < 360 ? [Math.floor(m / 36), m % 36] : [10 + Math.floor((m - 360) / 10), (m - 360) % 10]
  return alphabet[a]! + alphabet[b]!
}

/** What a chat message starts with to go to this tab: `/3`, `/1a`. */
export function chatAddress(t: OpenTab): string | null {
  const c = tabChar(t.index)
  return c === null ? null : `/${c}`
}

/** The tab a session is in: its own tab, else the harness working in it. */
export function sessionTab(l: Lists, sessionId: string): OpenTab | undefined {
  const tabs = (l.tabs ?? []).filter((t) => t.sessionId === sessionId)
  return tabs.find((t) => t.kind !== 'harness') ?? tabs[0]
}

/** The sessions harnesses work in: the Harnesses group lists them, under their harness. */
export function harnessSessionIds(l: Lists): Set<string> {
  return new Set((l.tabs ?? []).flatMap((t) => (t.kind === 'harness' && t.sessionId !== null ? [t.sessionId] : [])))
}

export type HarnessActivity = 'needs-you' | 'working' | 'failed'

/** What the harness's session is doing, in the order the session list ranks it; null when idle or it has none. */
export function harnessActivity(t: OpenTab, l: Lists): HarnessActivity | null {
  const id = t.sessionId
  if (id === null) return null
  if (l.needsYouSessionIds.includes(id)) return 'needs-you'
  if (l.workingSessionIds.includes(id)) return 'working'
  if ((l.failedSessionIds ?? []).includes(id)) return 'failed'
  return null
}
