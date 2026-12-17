import { useEffect, useLayoutEffect, useRef, useState, type PointerEvent as ReactPointerEvent } from 'react'
import { ChevronDown } from '../kit/icons'
import { MARK_LABELS } from '../../core/sessions/mark'
import type { SessionMark } from '../../core/wire/session'

/** The three marks a person can choose, in the order the menu shows them. */
export const CHOSEN_MARKS = ['on_hold', 'done', 'abandoned'] as const

/**
 * What a row that is already On hold can be moved to. On hold is left out
 * because the row is there: choosing it would change nothing.
 */
export const ON_HOLD_MARKS = ['done', 'abandoned'] as const

/** How close to the scroller's edge the panel may open before it flips up. */
const FLIP_SLACK = 8

/**
 * The control right of a row's age, on an Active tabs or On hold row: a bare
 * chevron that opens the marks the row can be moved to — On hold / Done /
 * Abandoned on Active tabs, Done / Abandoned on On hold.
 *
 * It is a `button`, not a link, so it can sit inside the row without the row
 * stopping being one link. Hover, keyboard and touch all open it, with no timer:
 *
 *  - hover: pointer enter/leave on the CONTROL and the PANEL, and only for a
 *    mouse. Scoping to the wrapper would open a menu on every row the pointer
 *    crosses; scoping to the control is what the requirement says ("hovering
 *    it"). The panel is a child of the same handler, so the pointer never
 *    crosses non-descendant space on its way down.
 *  - touch: a click, and only a click. `pointerenter` fires before `click` on a
 *    touch screen, so opening on it would open-then-close; gating hover on
 *    `pointerType === 'mouse'` is what makes a tap open once.
 *  - keyboard: focus opens, Tab walks the items, Escape closes and restores
 *    focus. `role="group"` with plain buttons, not `role="menu"`: a menu owes
 *    the user arrow-key roving focus, and the rail's neighbour
 *    (`RowFieldsChooser`) already uses a group with Tab.
 *
 * A click never closes an already-open panel: a mouse user whose hover opened
 * it would otherwise shut it by clicking. Closing is hover-out, Escape, an
 * outside pointerdown, choosing an item, or blur — an outside pointerdown and
 * tap-the-row being the only ways out on touch, where leave is gated off.
 */
export function SessionMarkMenu({ title, pending, onChoose, marks = CHOSEN_MARKS }: {
  /** The session's title, so a rail of buttons is unambiguous. */
  title: string
  /** The mark being applied, or null when nothing is in flight. */
  pending: SessionMark | null
  onChoose: (mark: SessionMark) => void
  /** The marks offered, in the order the panel shows them. */
  marks?: readonly SessionMark[]
}) {
  const [open, setOpen] = useState(false)
  const [openUp, setOpenUp] = useState(false)
  const box = useRef<HTMLDivElement>(null)
  const button = useRef<HTMLButtonElement>(null)
  const panel = useRef<HTMLDivElement>(null)
  // Escape restores focus to the button, and the button's own focus handler
  // would reopen the panel. This suppresses exactly that one focus event.
  const afterEscape = useRef(false)

  useEffect(() => {
    if (!open) return
    const away = (e: Event) => {
      if (e.target instanceof Node && box.current && !box.current.contains(e.target)) setOpen(false)
    }
    document.addEventListener('pointerdown', away)
    return () => document.removeEventListener('pointerdown', away)
  }, [open])

  // Flip up when there is no room below, and clamp when NEITHER side fits
  // (a short scroller) rather than being cut off by it.
  useLayoutEffect(() => {
    if (!open || !panel.current) return
    const scroller = panel.current.closest('.rail-scroll')
    const room = (scroller ?? document.documentElement).getBoundingClientRect()
    const anchor = button.current?.getBoundingClientRect()
    if (!anchor) return
    const below = room.bottom - anchor.bottom
    const above = anchor.top - room.top
    const height = panel.current.scrollHeight
    setOpenUp(below < Math.min(height, above))
    if (below < height && above < height) {
      panel.current.style.maxHeight = `${Math.max(FLIP_SLACK, Math.max(below, above) - FLIP_SLACK)}px`
    } else {
      panel.current.style.maxHeight = ''
    }
  }, [open])

  const mouse = (e: ReactPointerEvent) => e.pointerType === 'mouse'
  const choose = (mark: SessionMark) => {
    setOpen(false)
    // The item unmounts with the panel, so focus cannot stay on it; `RailList`
    // owns where focus goes next, because the control unmounts with the row.
    onChoose(mark)
  }

  return (
    <div
      ref={box}
      className="srow-mark"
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
        afterEscape.current = true
        button.current?.focus()
      }}
    >
      <button
        ref={button}
        type="button"
        className="srow-mark-btn"
        aria-haspopup="true"
        aria-expanded={open}
        aria-disabled={pending !== null || undefined}
        aria-label={pending ? `Moving to ${MARK_LABELS[pending]}…` : `Session status: ${title}`}
        data-owns-clicks
        onClick={() => {
          // Open when closed; never close an already-open panel.
          if (pending !== null) return
          setOpen(true)
        }}
      >
        {pending ? <span className="spin" style={{ width: 12, height: 12 }} /> : <ChevronDown />}
      </button>
      {open ? (
        <div
          ref={panel}
          className="srow-mark-panel"
          role="group"
          aria-label="Set session status"
          data-open-up={openUp || undefined}
          data-owns-clicks
        >
          {marks.map((mark) => (
            <button key={mark} type="button" className="srow-mark-item" onClick={() => choose(mark)}>
              {MARK_LABELS[mark]}
            </button>
          ))}
        </div>
      ) : null}
    </div>
  )
}
