import { useEffect, useRef, useState, type CSSProperties } from 'react'
import { createPortal } from 'react-dom'
import { parkingChoices, PARKING_LABELS, type Parking } from '../../core/sessions/parking'
import type { ParkingStatus } from '../../core/wire/session'
import { sessionTitle, type SessionInfo } from '../../core/wire/session'
import { useStore } from '../bind/core'
import { ChevronDown } from '../kit/icons'

/**
 * The overlay root the menu portals into.
 *
 * It must be INSIDE `.seal`, not `document.body`. Every rule in `seal.css`/
 * `app.css` is `.seal`-prefixed and every design token is declared on
 * `.seal-light`/`.seal-dark`, and `.seal` sits on an inner div of `AppShell`,
 * not on `<body>` — so a menu appended to `<body>` renders completely unstyled.
 *
 * The container is derived from the TRIGGER's own node, never from
 * `document.activeElement`: Safari does not move focus to a `<button>` on
 * click, so after clicking the trigger `activeElement` can still be `<body>`,
 * and the menu would port to the wrong place — in the narrow layout, outside
 * the `<dialog>`'s top layer, and inert beneath the backdrop.
 */
function overlayFor(trigger: HTMLElement | null): HTMLElement {
  const dialog = trigger?.closest('dialog[open]')
  if (dialog instanceof HTMLElement) return dialog
  const seal = trigger?.closest('.seal')
  if (seal instanceof HTMLElement) return seal
  return document.body
}

/**
 * A status control: a small trigger that opens the menu of statuses this
 * session can be moved to.
 *
 * Not a native `<select>`: the trigger has to be a small control that sits at a
 * row's right edge (or in the page head) and opens a styled menu, which a
 * native select cannot be made to do without shifting the layout.
 *
 * `role="menu"` with `role="menuitem"` children, NOT `menuitemradio`: the
 * current status is filtered out of the menu, so a radio group would have no
 * selected radio, which is invalid. This is a command menu.
 *
 * The accessible name carries the session title and the current status. Status
 * alone would leave every row exposing an identically named button, giving a
 * screen-reader user no way to tell which session it belongs to (WCAG 2.4.6).
 */
export function ParkingMenu({ session, status, parking }: {
  session: SessionInfo
  /** The status to show for this session right now (optimistic while a change is in flight). */
  status: ParkingStatus
  parking: Parking
}) {
  const [open, setOpen] = useState(false)
  const trigger = useRef<HTMLButtonElement>(null)
  const menu = useRef<HTMLDivElement>(null)
  // Read once per render; the store keeps the row's own label current.
  useStore(parking)
  const title = sessionTitle(session)
  const choices = parkingChoices(status)

  // Escape closes without acting and returns focus to the trigger; a press
  // outside closes too. The listeners are on the document because the menu is
  // portaled out of the row, so no ancestor sees these events.
  useEffect(() => {
    if (!open) return
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') { e.preventDefault(); setOpen(false); trigger.current?.focus() }
    }
    const onDown = (e: globalThis.MouseEvent) => {
      if (!(e.target instanceof Node)) return
      if (menu.current?.contains(e.target) || trigger.current?.contains(e.target)) return
      setOpen(false)
    }
    // A `position: fixed` menu keeps its viewport coordinates, so it would stay
    // where it was while its row scrolls out from under it. `scroll` does not
    // bubble, so the listener is registered in the CAPTURE phase: that is what
    // catches the rail's inner `.rail-scroll` scrolling, not just the window.
    const close = () => setOpen(false)
    document.addEventListener('keydown', onKey)
    document.addEventListener('mousedown', onDown)
    window.addEventListener('resize', close)
    window.addEventListener('scroll', close, true)
    return () => {
      document.removeEventListener('keydown', onKey)
      document.removeEventListener('mousedown', onDown)
      window.removeEventListener('resize', close)
      window.removeEventListener('scroll', close, true)
    }
  }, [open])

  // The first item takes focus on open, so the arrow keys have somewhere to start.
  useEffect(() => {
    if (open) menu.current?.querySelector<HTMLButtonElement>('[role="menuitem"]')?.focus()
  }, [open])

  if (choices.length === 0) return null
  const id = `parking-menu-${session.id}`
  return (
    <>
      <button
        ref={trigger}
        type="button"
        className="icon-btn parking-trigger"
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? id : undefined}
        aria-label={`Change status for ${title} (currently ${PARKING_LABELS[status]})`}
        title={`Change status (currently ${PARKING_LABELS[status]})`}
        onClick={() => setOpen((o) => !o)}
      >
        <ChevronDown />
      </button>
      {open ? createPortal(
        <div
          ref={menu}
          id={id}
          role="menu"
          // Focusable programmatically (never by Tab) so the container can
          // receive focus when the trigger opens it; the items are the stops.
          tabIndex={-1}
          aria-label={`Status for ${title}`}
          className="parking-menu"
          style={menuPosition(trigger.current)}
          // Arrows move between items; the menu is a command menu, so Tab
          // leaves it (items are tabIndex={-1}) rather than walking it.
          onKeyDown={(e) => {
            const items = [...(menu.current?.querySelectorAll<HTMLButtonElement>('[role="menuitem"]') ?? [])]
            const at = items.indexOf(document.activeElement as HTMLButtonElement)
            if (e.key === 'ArrowDown') { e.preventDefault(); items[(at + 1) % items.length]?.focus() }
            if (e.key === 'ArrowUp') { e.preventDefault(); items[(at - 1 + items.length) % items.length]?.focus() }
            if (e.key === 'Home') { e.preventDefault(); items[0]?.focus() }
            if (e.key === 'End') { e.preventDefault(); items[items.length - 1]?.focus() }
          }}
        >
          {choices.map((to) => (
            <button
              key={to}
              type="button"
              role="menuitem"
              tabIndex={-1}
              onClick={() => { setOpen(false); void parking.set(session.id, to) }}
            >
              {PARKING_LABELS[to]}
            </button>
          ))}
        </div>,
        overlayFor(trigger.current),
      ) : null}
    </>
  )
}

/**
 * Where the menu sits: under the trigger, right-aligned, in viewport
 * coordinates (so it is correct inside a scrolling rail and inside a dialog).
 */
function menuPosition(trigger: HTMLElement | null): CSSProperties {
  if (!trigger) return { position: 'fixed', top: 0, left: 0 }
  const r = trigger.getBoundingClientRect()
  return { position: 'fixed', top: r.bottom + 4, left: Math.max(4, r.right - 160) }
}
