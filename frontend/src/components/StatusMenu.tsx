import { useCallback, useEffect, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import type { SessionStatus } from '../types'
import { SETTABLE_STATUSES, sessionStatusLabel } from '../types'

/** How long the pointer must rest on the trigger before the menu opens. Short
 *  enough to feel immediate, long enough that sweeping the cursor across the
 *  sidebar while scanning does not flash a menu on every row it crosses. */
export const HOVER_OPEN_DWELL_MS = 120

/** How long the menu survives after the pointer leaves it. Without this,
 *  moving diagonally from the trigger toward a menu item exits the trigger
 *  first and the menu vanishes before the pointer arrives — the classic
 *  hover-menu frustration. The delay is the travel budget. */
export const HOVER_CLOSE_DELAY_MS = 150

/** The status control that replaced the ✕ on session rows.
 *
 *  Opens on HOVER (after a short dwell), and also on click / Enter / Space, so
 *  it is fully usable without a mouse. Hover-to-open is the operator's
 *  preference: parking a session is the common action and this is one fewer
 *  click. Keyboard users get the same menu, just via the keyboard.
 *
 *  The menu is rendered through a portal with `position: fixed`: rows live
 *  inside an `overflow-y: auto` scroll container, which clips absolutely
 *  positioned descendants, so an inline menu would be cut off on the last rows
 *  of a long list — including the `Archived` item, which is the one users are
 *  most likely to want on an old row.
 *
 *  `current` is the session's stored status, or `null`/`undefined` when it is
 *  unknown (an older server, or a row reached over the REST fallback). Unknown
 *  renders as *no item selected* rather than as `recent`: the row must not
 *  claim a fact the server never stated.
 */
export function StatusMenu({
  current,
  onSetStatus,
  label,
  testId,
}: {
  current: SessionStatus | null | undefined
  onSetStatus: (s: SessionStatus) => void
  /** Human label for the row this menu belongs to, used in aria-label/title. */
  label: string
  testId?: string
}) {
  const [open, setOpen] = useState(false)
  const [rect, setRect] = useState<DOMRect | null>(null)
  const triggerRef = useRef<HTMLButtonElement | null>(null)
  const menuRef = useRef<HTMLDivElement | null>(null)
  const openTimer = useRef<ReturnType<typeof setTimeout> | null>(null)
  const closeTimer = useRef<ReturnType<typeof setTimeout> | null>(null)

  const clearTimers = useCallback(() => {
    if (openTimer.current) { clearTimeout(openTimer.current); openTimer.current = null }
    if (closeTimer.current) { clearTimeout(closeTimer.current); closeTimer.current = null }
  }, [])

  const doOpen = useCallback(() => {
    clearTimers()
    const el = triggerRef.current
    if (!el) return
    setRect(el.getBoundingClientRect())
    setOpen(true)
  }, [clearTimers])

  const doClose = useCallback(() => {
    clearTimers()
    setOpen(false)
  }, [clearTimers])

  /** Open after the dwell, cancelled if the pointer leaves first. */
  const scheduleOpen = useCallback(() => {
    if (open) return
    if (closeTimer.current) { clearTimeout(closeTimer.current); closeTimer.current = null }
    if (openTimer.current) return
    openTimer.current = setTimeout(() => {
      openTimer.current = null
      doOpen()
    }, HOVER_OPEN_DWELL_MS)
  }, [open, doOpen])

  /** Keep the menu alive briefly so the pointer can travel to it. */
  const scheduleClose = useCallback(() => {
    if (openTimer.current) { clearTimeout(openTimer.current); openTimer.current = null }
    if (closeTimer.current) return
    closeTimer.current = setTimeout(() => {
      closeTimer.current = null
      setOpen(false)
    }, HOVER_CLOSE_DELAY_MS)
  }, [])

  useEffect(() => clearTimers, [clearTimers])

  // Outside click closes. Deliberately NOT `blur`: blur fires before a menu
  // item's click handler, so the selection would be lost every time.
  useEffect(() => {
    if (!open) return
    const onDown = (e: MouseEvent) => {
      const t = e.target as Node | null
      if (triggerRef.current?.contains(t)) return
      if (menuRef.current?.contains(t)) return
      doClose()
    }
    document.addEventListener('mousedown', onDown)
    return () => document.removeEventListener('mousedown', onDown)
  }, [open, doClose])

  // The portal is positioned from a snapshot rect; if the row scrolls or the
  // window resizes, close rather than leave the menu pointing at nothing.
  useEffect(() => {
    if (!open) return
    const onScrollOrResize = () => doClose()
    window.addEventListener('scroll', onScrollOrResize, true)
    window.addEventListener('resize', onScrollOrResize)
    return () => {
      window.removeEventListener('scroll', onScrollOrResize, true)
      window.removeEventListener('resize', onScrollOrResize)
    }
  }, [open, doClose])

  const onSelect = (s: SessionStatus) => {
    doClose()
    onSetStatus(s)
  }

  const onKeyDown = (e: React.KeyboardEvent) => {
    if (e.key === 'Enter' || e.key === ' ' || e.key === 'ArrowDown') {
      e.preventDefault()
      doOpen()
    } else if (e.key === 'Escape') {
      e.preventDefault()
      doClose()
      triggerRef.current?.focus()
    }
  }

  return (
    <>
      <button
        ref={triggerRef}
        type="button"
        className="status-menu-trigger"
        data-testid={testId}
        title={`Change status (${label})`}
        aria-label={`Change status for ${label}`}
        aria-haspopup="listbox"
        aria-expanded={open}
        onClick={(e) => {
          e.stopPropagation()
          if (open) doClose(); else doOpen()
        }}
        onKeyDown={onKeyDown}
        onMouseEnter={scheduleOpen}
        onMouseLeave={scheduleClose}
        onFocus={scheduleOpen}
      >
        <svg
          width="11" height="11" viewBox="0 0 16 16" fill="none"
          stroke="currentColor" strokeWidth="1.6" strokeLinecap="round"
          strokeLinejoin="round" aria-hidden="true"
        >
          <path d="M4 6 L8 10 L12 6" />
        </svg>
      </button>
      {open && rect && createPortal(
        <div
          ref={menuRef}
          className="status-menu-list"
          role="listbox"
          aria-label={`Status for ${label}`}
          data-testid={testId ? `${testId}-menu` : undefined}
          onMouseEnter={clearTimers}
          onMouseLeave={scheduleClose}
          style={menuPosition(rect)}
        >
          {SETTABLE_STATUSES.map((s) => (
            <button
              key={s}
              type="button"
              role="option"
              aria-selected={s === current}
              className={`status-menu-item${s === current ? ' status-menu-item-current' : ''}`}
              onClick={(e) => { e.stopPropagation(); onSelect(s) }}
            >
              {sessionStatusLabel[s]}
            </button>
          ))}
        </div>,
        document.body,
      )}
    </>
  )
}

/** Place the menu next to the trigger, flipping above it when there is not
 *  enough room below (the sidebar's last rows). */
function menuPosition(rect: DOMRect): React.CSSProperties {
  const menuHeight = SETTABLE_STATUSES.length * 24 + 8
  const spaceBelow = window.innerHeight - rect.bottom
  const flip = spaceBelow < menuHeight && rect.top > menuHeight
  return {
    position: 'fixed',
    left: rect.left,
    ...(flip ? { bottom: window.innerHeight - rect.top + 2 } : { top: rect.bottom + 2 }),
    zIndex: 60,
  }
}
