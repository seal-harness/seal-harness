import { memo, useId } from 'react'
import type { TurnWorkRow as Row } from '../../core/transcript/messages'
import { ChevronDown, ChevronRight } from '../kit/icons'

/**
 * The one line standing in for a turn's work: how long, how many steps, and what
 * ran. It is the turn's own expand/collapse control, so a person can open this one
 * turn without moving the level, and close it at a position that shows everything.
 *
 * It carries `data-scroll-key` and `tabIndex` like every other row: the page selects
 * rows by that attribute alone (`scrollDom.ts`), so without it this row would be
 * invisible to the height cache, the edge measurements, the pinned set and the
 * reading keys.
 */
export const TurnWorkRow = memo(function TurnWorkRow({
  row,
  tabIndex = -1,
  open,
  onToggle,
  controls,
}: {
  row: Row
  tabIndex?: number
  /** The turn's work is shown. */
  open: boolean
  onToggle: () => void
  /** The id of the element this row's control expands. */
  controls?: string
}) {
  const fallback = useId()
  return (
    <article className="msg" data-scroll-key={row.key} tabIndex={tabIndex} aria-label={`Work of the turn: ${row.text}`}>
      <button
        type="button"
        className="turn-work qrow-text"
        aria-expanded={open}
        aria-controls={open ? (controls ?? fallback) : undefined}
        // A short accessible name (good for voice control, and it is announced on every
        // press); what the press does lives in the description, which flips with state.
        aria-label="Turn work"
        aria-description={open ? 'Show only the conversation of this turn' : "Show this turn's work"}
        title={open ? 'Show only the conversation of this turn' : "Show this turn's work"}
        onClick={onToggle}
      >
        {open ? <ChevronDown /> : <ChevronRight />}
        <span className="clip">{row.text}</span>
      </button>
    </article>
  )
})
