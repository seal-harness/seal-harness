/**
 * Moving between sessions from the keyboard, in the order the session list
 * shows them: Active tabs, then On hold, then Recent (archived sessions are
 * left out; they are hidden in the list until asked for).
 */

import type { Lists, SessionInfo } from '../wire/session'
import { groupSessions } from './list'

/** The sessions in list order, archived ones left out. */
export function listOrder(lists: Lists, isUnread?: (s: SessionInfo) => boolean): string[] {
  const g = groupSessions(lists, isUnread)
  return [...g.active, ...g.onHold, ...g.idle].map((s) => s.id)
}

/**
 * The next session waiting for a person after the open one, wrapping
 * round to the first; the first when the open one isn't waiting.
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
export function stepSession(lists: Lists, openId: string | undefined, step: 1 | -1, isUnread?: (s: SessionInfo) => boolean): string | undefined {
  const ids = listOrder(lists, isUnread)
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

/** Where a session key leads from the open session; none when it leads nowhere. */
export function sessionKeyTarget(lists: Lists, openId: string | undefined, key: SessionKey, isUnread?: (s: SessionInfo) => boolean): string | undefined {
  if (key === 'next-needs-you') return nextNeedingYou(lists, openId)
  return stepSession(lists, openId, key === 'next' ? 1 : -1, isUnread)
}
