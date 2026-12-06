import { useEffect, useRef } from 'react'
import { sessionKey, sessionKeyTarget, type ShownSections } from '../../core/sessions/navigation'
import type { SessionGroups } from '../../core/sessions/list'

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
export function useSessionKeys(
  groups: SessionGroups | null,
  openId: string | undefined,
  shown?: ShownSections,
): void {
  const now = useRef({ groups, openId, shown })
  now.current = { groups, openId, shown }
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const key = sessionKey(e)
      if (!key || e.defaultPrevented || (e.repeat && key === 'next-needs-you')) return
      if (typingIn(e.target)) return
      if (document.querySelector('dialog[open]:not([aria-label="Session list"])')) return
      const { groups: g, openId: id, shown: sh } = now.current
      if (!g) return
      e.preventDefault()
      // The rail's own view model, so the keyboard walks exactly what is on
      // screen — including the optimistic statuses and the expanded folds.
      const target = sessionKeyTarget(g, id, key, sh)
      if (target) navigate({ page: 'session', id: target })
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [])
}
