/**
 * The "Jump to" search: sessions by title, then sessions whose message text
 * matched (found by the gateway), the settings pages and a few actions, as
 * one list. Opening a result only changes the page; it never writes anything.
 * The chosen result is held by its key, so it stays put while the session
 * list changes underneath.
 */

import type { Route, SettingsSection } from '../routes'
import { groupSessions, sessionOrigin } from '../sessions/list'
import { nextNeedingYou, SESSION_KEYS } from '../sessions/navigation'
import { sessionTitle, type Lists, type SessionInfo } from '../wire/session'

export type JumpGroup = 'Sessions' | 'In messages' | 'Settings' | 'Actions'

export type JumpItem = {
  key: string
  group: JumpGroup
  label: string
  detail: string
  /** The part of the label the search matched, as [start, end). */
  match: [number, number] | null
  /** Where it leads; null when it leads nowhere just now. */
  target: Route | null
  /** The keyboard shortcut that does the same, as shown. */
  keys?: string
}

/** A session whose messages contain the search text, with a piece of the text around it. */
export type TextMatch = { session: SessionInfo; archived: boolean; excerpt: string }

export type JumpExtras = {
  /** Text matches for this query; sessions already found by title are left out. */
  textMatches?: readonly TextMatch[]
  /** List the actions, for the open session. */
  actions?: { openId: string | undefined }
}

/** At most this many sessions are listed, so a long history stays quick. */
export const MAX_SESSIONS = 50

function matchIn(label: string, query: string): [number, number] | null | undefined {
  if (!query) return null
  const at = label.toLowerCase().indexOf(query)
  return at < 0 ? undefined : [at, at + query.length]
}

export function jumpResults(
  lists: Lists | undefined,
  query: string,
  settings: readonly { section: SettingsSection; label: string }[],
  extras: JumpExtras = {},
): JumpItem[] {
  const q = query.trim().toLowerCase()
  const out: JumpItem[] = []
  if (lists) {
    const g = groupSessions(lists)
    const rows = [
      ...g.needsYou.map((s) => ({ s, state: 'Needs you' })),
      ...g.working.map((s) => ({ s, state: 'Working' })),
      ...g.failed.map((s) => ({ s, state: 'Failed' })),
      ...g.idle.map((s) => ({ s, state: 'Idle' })),
      ...g.archived.map((s) => ({ s, state: 'Archived' })),
    ]
    for (const { s, state } of rows) {
      const label = sessionTitle(s)
      const match = matchIn(label, q)
      if (match === undefined) continue
      out.push({
        key: `session:${s.id}`,
        group: 'Sessions',
        label,
        detail: [state, sessionOrigin(s)].filter(Boolean).join(' · '),
        match,
        target: { page: 'session', id: s.id },
      })
      if (out.length >= MAX_SESSIONS) break
    }
  }
  if (q && extras.textMatches) {
    const found = new Set(out.map((i) => i.key))
    for (const t of extras.textMatches) {
      const key = `session:${t.session.id}`
      if (found.has(key)) continue
      found.add(key)
      out.push({ key: `text:${t.session.id}`, group: 'In messages', label: sessionTitle(t.session), detail: t.excerpt, match: null, target: { page: 'session', id: t.session.id } })
    }
  }
  for (const { section, label: name } of settings) {
    const label = `Settings: ${name}`
    const match = matchIn(label, q)
    if (match === undefined) continue
    out.push({ key: `settings:${section}`, group: 'Settings', label, detail: `Opens the ${name} settings.`, match, target: { page: 'settings', section } })
  }
  if (extras.actions && lists) {
    const waiting = groupSessions(lists).needsYou.length
    const next = nextNeedingYou(lists, extras.actions.openId)
    const actions: JumpItem[] = [
      { key: 'action:new', group: 'Actions', label: 'New session', detail: '', match: null, target: { page: 'start' } },
      {
        key: 'action:next-needs-you',
        group: 'Actions',
        label: 'Go to next session that needs you',
        detail: waiting === 0 ? 'No session needs you now' : waiting === 1 ? '1 session needs you now' : `${waiting} sessions need you now`,
        match: null,
        target: next ? { page: 'session', id: next } : null,
        keys: SESSION_KEYS['next-needs-you'].label,
      },
    ]
    // Actions are always listed, whatever the search.
    out.push(...actions)
  }
  return out
}

/** The result that is chosen: the one picked before if it is still listed, else the first. */
export function chosenKey(items: readonly JumpItem[], picked: string | undefined): string | undefined {
  return items.some((i) => i.key === picked) ? picked : items[0]?.key
}

/** The result one step up (-1) or down (1) from the chosen one; stops at the ends. */
export function moveChoice(items: readonly JumpItem[], picked: string | undefined, step: -1 | 1): string | undefined {
  const current = chosenKey(items, picked)
  const at = items.findIndex((i) => i.key === current)
  if (at < 0) return current
  return items[Math.min(items.length - 1, Math.max(0, at + step))]?.key
}
