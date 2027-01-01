import { useEffect, useLayoutEffect, useRef, useState, type PointerEvent as ReactPointerEvent } from 'react'
import { Bug } from '../kit/icons'

export type BugChoice = 'record' | 'screenshot'

/**
 * The bug control in the top bar: an icon that opens a two-item menu.
 *
 * The interaction is `SessionMarkMenu`'s, copied in behaviour: mouse hover opens
 * (gated on `pointerType === 'mouse'`, so a touch tap opens once instead of
 * open-then-close), keyboard focus opens, Escape closes and returns focus (with
 * the one refocus suppressed), an outside pointerdown closes, and choosing an
 * item closes and returns focus to the icon before the picker opens. A
 * `role="group"` with plain buttons, not `role="menu"`.
 */
export function BugMenu({ onPick, buttonRef }: { onPick: (choice: BugChoice) => void; buttonRef?: React.RefObject<HTMLButtonElement | null> }) {
  const [open, setOpen] = useState(false)
  const [openUp, setOpenUp] = useState(false)
  const box = useRef<HTMLDivElement>(null)
  const inner = useRef<HTMLButtonElement>(null)
  const button = buttonRef ?? inner
  const panel = useRef<HTMLDivElement>(null)
  const afterEscape = useRef(false)

  useEffect(() => {
    if (!open) return
    const away = (e: Event) => {
      if (e.target instanceof Node && box.current && !box.current.contains(e.target)) setOpen(false)
    }
    document.addEventListener('pointerdown', away)
    return () => document.removeEventListener('pointerdown', away)
  }, [open])

  // Flip up when there is no room below. The top bar has no scroller ancestor, so
  // the viewport is what it measures against — SessionMarkMenu's rule.
  useLayoutEffect(() => {
    if (!open || !panel.current) return
    const anchor = button.current?.getBoundingClientRect()
    if (!anchor) return
    const below = document.documentElement.clientHeight - anchor.bottom
    const above = anchor.top
    const height = panel.current.scrollHeight
    setOpenUp(below < Math.min(height, above))
  }, [open])

  const mouse = (e: ReactPointerEvent) => e.pointerType === 'mouse'
  const choose = (choice: BugChoice) => {
    setOpen(false)
    // The item unmounts with the panel; focus goes back to the icon that opened it.
    // The icon's own focus handler would reopen the panel, so suppress that one event.
    afterEscape.current = true
    button.current?.focus()
    onPick(choice)
  }

  return (
    <div
      ref={box}
      className="bug-menu"
      onPointerEnter={(e) => { if (mouse(e)) setOpen(true) }}
      onPointerLeave={(e) => { if (mouse(e)) setOpen(false) }}
      onFocus={() => { if (afterEscape.current) { afterEscape.current = false; return } setOpen(true) }}
      onBlur={(e) => {
        if (e.relatedTarget instanceof Node && box.current?.contains(e.relatedTarget)) return
        setOpen(false)
      }}
      onKeyDown={(e) => {
        if (e.key !== 'Escape' || !open) return
        e.stopPropagation()
        setOpen(false)
        // Only arm the suppression if focus actually moves: with the icon already
        // focused, focus() is a no-op and no focus event would consume the flag.
        if (document.activeElement !== button.current) {
          afterEscape.current = true
          button.current?.focus()
        }
      }}
    >
      <button
        ref={button}
        type="button"
        className="icon-btn"
        aria-haspopup="true"
        aria-expanded={open}
        aria-label="Report a bug"
        onClick={() => { if (!open) setOpen(true) }}
      >
        <Bug />
      </button>
      {open ? (
        <div
          ref={panel}
          className="srow-mark-panel"
          role="group"
          aria-label="Report a bug"
          data-open-up={openUp || undefined}
        >
          <button type="button" className="srow-mark-item" onClick={() => choose('record')}>Record a video</button>
          <button type="button" className="srow-mark-item" onClick={() => choose('screenshot')}>Screenshot a region</button>
        </div>
      ) : null}
    </div>
  )
}
