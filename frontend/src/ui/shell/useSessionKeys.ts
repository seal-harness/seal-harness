import { useEffect, useRef } from 'react'
import { sessionKey, sessionKeyTarget } from '../../core/sessions/navigation'
import type { Unread } from '../../core/sessions/unread'
import type { Lists } from '../../core/wire/session'
import { navigate } from './router'

/**
 * Typing here goes to the field: shortcuts stay out of the way. An empty
 * message box (marked `data-session-keys`) holds no typing yet, so the keys
 * still work there: arriving at a session puts the cursor in it.
 */
function typingIn(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) return false
  if (target instanceof HTMLTextAreaElement && target.dataset.sessionKeys !== undefined && target.value === '') return false
  return target.isContentEditable || target.closest('input, textarea, select, [contenteditable=""], [contenteditable="true"]') !== null
}

/**
 * Alt ↓ / Alt ↑ open the next or previous session in the list; Alt Shift ↓
 * the next one that needs you. Not while typing in a field, and not over a
 * dialog other than the session list itself.
 */
export function useSessionKeys(lists: Lists | undefined, openId: string | undefined, unread?: Unread): void {
  const now = useRef({ lists, openId, unread })
  now.current = { lists, openId, unread }
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const key = sessionKey(e)
      if (!key || e.defaultPrevented || (e.repeat && key === 'next-needs-you')) return
      if (typingIn(e.target)) return
      if (document.querySelector('dialog[open]:not([aria-label="Session list"])')) return
      const { lists: l, openId: id, unread: u } = now.current
      if (!l) return
      e.preventDefault()
      const target = sessionKeyTarget(l, id, key, u ? (s) => u.isUnread(s) : undefined)
      if (target) navigate({ page: 'session', id: target })
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [])
}
