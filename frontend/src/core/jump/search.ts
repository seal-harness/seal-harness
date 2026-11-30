/**
 * The "Jump to" search: sessions by title and the settings pages, as one
 * list. Opening a result only changes the page; it never writes anything.
 * The chosen result is held by its key, so it stays put while the session
 * list changes underneath.
 */

import type { Route, SettingsSection } from '../routes'
import { groupSessions, sessionOrigin } from '../sessions/list'
import { sessionTitle, type Lists } from '../wire/session'

export type JumpItem = {
  key: string
  group: 'Sessions' | 'Settings'
  label: string
  detail: string
  /** The part of the label the search matched, as [start, end). */
  match: [number, number] | null
  target: Route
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
): JumpItem[] {
  const q = query.trim().toLowerCase()
  const out: JumpItem[] = []
  if (lists) {
    const g = groupSessions(lists)
    const rows = [
      ...g.working.map((s) => ({ s, state: 'Working' })),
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
  for (const { section, label: name } of settings) {
    const label = `Settings: ${name}`
    const match = matchIn(label, q)
    if (match === undefined) continue
    out.push({ key: `settings:${section}`, group: 'Settings', label, detail: `Opens the ${name} settings.`, match, target: { page: 'settings', section } })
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
