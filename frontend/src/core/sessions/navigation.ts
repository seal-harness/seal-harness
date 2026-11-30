/**
 * Moving between sessions from the keyboard, in the order the session list
 * shows them: Needs you, then Working, then Idle (archived sessions are
 * left out; they are hidden in the list until asked for).
 */

import type { Lists } from '../wire/session'
import { groupSessions } from './list'

/** The sessions in list order, archived ones left out. */
export function listOrder(lists: Lists): string[] {
  const g = groupSessions(lists)
  return [...g.needsYou, ...g.working, ...g.idle].map((s) => s.id)
}

/**
 * The next session in the Needs you group after the open one, wrapping
 * round to the first; the first when the open one isn't in the group.
 * None when no other session needs you.
 */
export function nextNeedingYou(lists: Lists, openId: string | undefined): string | undefined {
  const ids = groupSessions(lists).needsYou.map((s) => s.id)
  const at = openId === undefined ? -1 : ids.indexOf(openId)
  const next = ids[(at + 1) % Math.max(1, ids.length)]
  return next === openId ? undefined : next
}

/**
 * The session one step down (1) or up (-1) the list from the open one;
 * none past either end. With no session open, or an archived one, down
 * gives the first and up the last.
 */
export function stepSession(lists: Lists, openId: string | undefined, step: 1 | -1): string | undefined {
  const ids = listOrder(lists)
  const at = openId === undefined ? -1 : ids.indexOf(openId)
  if (at < 0) return step === 1 ? ids[0] : ids[ids.length - 1]
  return ids[at + step]
}

export type SessionKey = 'next' | 'previous' | 'next-needs-you'

/**
 * The keys, as shown to people and as `aria-keyshortcuts` names them.
 * Alt with the arrow keys: no browser uses them, and outside a text field
 * they do nothing else (Alt Left and Right, the browser's back and forward,
 * are left alone).
 */
export const SESSION_KEYS: Record<SessionKey, { label: string; aria: string }> = {
  'next': { label: 'Alt ↓', aria: 'Alt+ArrowDown' },
  'previous': { label: 'Alt ↑', aria: 'Alt+ArrowUp' },
  'next-needs-you': { label: 'Alt Shift ↓', aria: 'Alt+Shift+ArrowDown' },
}

/** Which session key a key press is, if any. */
export function sessionKey(e: { key: string; altKey: boolean; shiftKey: boolean; ctrlKey: boolean; metaKey: boolean }): SessionKey | null {
  if (!e.altKey || e.ctrlKey || e.metaKey) return null
  if (e.key === 'ArrowDown') return e.shiftKey ? 'next-needs-you' : 'next'
  if (e.key === 'ArrowUp' && !e.shiftKey) return 'previous'
  return null
}

/** Where a session key leads from the open session; none when it leads nowhere. */
export function sessionKeyTarget(lists: Lists, openId: string | undefined, key: SessionKey): string | undefined {
  if (key === 'next-needs-you') return nextNeedingYou(lists, openId)
  return stepSession(lists, openId, key === 'next' ? 1 : -1)
}
