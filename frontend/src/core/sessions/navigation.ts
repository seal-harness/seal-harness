/**
 * Moving between sessions from the keyboard, in the order the session list
 * shows them: Active, then the parked groups that are currently visible and
 * expanded.
 *
 * `listOrder` takes the rail's already-computed view model rather than `Lists`,
 * because the rendered order is not derivable from `Lists` alone: visibility
 * needs the history window and the tabbed set, and the optimistic status map
 * lives in the rail. Re-deriving it here would let Alt-↓ skip a row that is on
 * screen and land on one that is filtered out.
 */

import type { SessionGroups } from './list'

/** Which parked sections the rail is currently showing. Active is always shown. */
export type ShownSections = {
  /** The parked groups that are visible after the window filter AND expanded. */
  backlog: boolean
  done: boolean
  canceled: boolean
}

/**
 * The sessions in the order the rail shows them.
 *
 * Active is always traversable. A parked group is traversable only when it is
 * both visible and expanded — collapsed rows are not on screen, and walking
 * into them would take the keyboard somewhere the eye cannot follow. That is a
 * deliberate change from today's behaviour, which walked into Archived whether
 * it was open or not.
 */
export function listOrder(g: SessionGroups, shown: ShownSections = { backlog: false, done: false, canceled: false }): string[] {
  const parked = [
    ...(shown.backlog ? g.backlog : []),
    ...(shown.done ? g.done : []),
    ...(shown.canceled ? g.canceled : []),
  ]
  return [...g.active, ...parked].map((s) => s.id)
}

/**
 * The next session waiting for a person after the open one, wrapping
 * round to the first; the first when the open one isn't waiting.
 * None when no other session needs you.
 */
export function nextNeedingYou(g: SessionGroups, openId: string | undefined): string | undefined {
  const ids = g.needsYou.map((s) => s.id)
  const at = openId === undefined ? -1 : ids.indexOf(openId)
  const next = ids[(at + 1) % Math.max(1, ids.length)]
  return next === openId ? undefined : next
}

/**
 * The session one step down (1) or up (-1) the list from the open one;
 * none past either end. With no session open, or one that is not in the
 * current order, down gives the first and up the last.
 */
export function stepSession(g: SessionGroups, openId: string | undefined, step: 1 | -1, shown?: ShownSections): string | undefined {
  const ids = listOrder(g, shown)
  const at = openId === undefined ? -1 : ids.indexOf(openId)
  if (at < 0) return step === 1 ? ids[0] : ids[ids.length - 1]
  return ids[at + step]
}

export type SessionKey = 'next' | 'previous' | 'next-needs-you'

/**
 * Which session key a key press is, if any. Alt with the arrow keys: no
 * browser uses them, and outside a text field they do nothing else (Alt
 * Left and Right, the browser's back and forward, are left alone).
 */
export function sessionKey(e: { key: string; altKey: boolean; shiftKey: boolean; ctrlKey: boolean; metaKey: boolean }): SessionKey | null {
  if (!e.altKey || e.ctrlKey || e.metaKey) return null
  if (e.key === 'ArrowDown') return e.shiftKey ? 'next-needs-you' : 'next'
  if (e.key === 'ArrowUp' && !e.shiftKey) return 'previous'
  return null
}

/**
 * Where a session key leads from the open session; none when it leads nowhere.
 *
 * Takes the rail's already-computed `SessionGroups`, for the same reason
 * `listOrder` does: re-deriving them here from `Lists` would walk the fresh
 * optimistic order while the screen still showed the previous one, so a key
 * press could skip a row that is on screen or land on one that is not.
 */
export function sessionKeyTarget(
  g: SessionGroups,
  openId: string | undefined,
  key: SessionKey,
  shown?: ShownSections,
): string | undefined {
  if (key === 'next-needs-you') return nextNeedingYou(g, openId)
  return stepSession(g, openId, key === 'next' ? 1 : -1, shown)
}
