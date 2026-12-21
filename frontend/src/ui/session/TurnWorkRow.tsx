import { memo, useId } from 'react'
import type { TurnWorkRow as Row } from '../../core/transcript/messages'
import { ChevronDown, ChevronRight } from '../kit/icons'

// Read by assistive technology only, never drawn: inline, like the transcript's own UNSEEN
// object. `hidden`/`display:none` would remove it from assistive technology as well as sight.
const UNSEEN = { position: 'absolute', width: 1, height: 1, overflow: 'hidden', clip: 'rect(0 0 0 0)', whiteSpace: 'nowrap' } as const

/**
 * The one line standing in for a turn's work: how long, how many steps, and what
 * ran. It is the turn's own expand/collapse control, so a person can open this one
 * turn without moving the level, and close it at a position that shows everything.
 *
 * It wears the transcript's own box — the bordered, rounded, surfaced frame the
 * thinking and steps rows wear — rather than the bare one-line control it used to
 * be. That is what lines its chevron up with theirs: the earlier version put its
 * chevron to the left of every thinking box's, and read as a stray label at the
 * column's edge rather than as a row of the transcript.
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
  const descriptionId = `${fallback}-desc`
  return (
    <article className="msg" data-scroll-key={row.key} tabIndex={tabIndex} aria-label={`Work of the turn: ${row.text}`}>
      <button
        type="button"
        className="step turn-work"
        aria-expanded={open}
        aria-controls={open ? (controls ?? fallback) : undefined}
        // A short accessible name (good for voice control, and it is announced on every
        // press); what the press does lives in a described element, which flips with state.
        // `aria-description` is not supported on a button's role, so this is a real element
        // referenced by `aria-describedby` — the same pattern the DetailControl uses.
        aria-label="Turn work"
        aria-describedby={descriptionId}
        title={open ? 'Show only the conversation of this turn' : "Show this turn's work"}
        onClick={onToggle}
      >
        {open ? <ChevronDown /> : <ChevronRight />}
        <span className="clip">{row.text}</span>
      </button>
      <span id={descriptionId} style={UNSEEN}>{open ? 'Show only the conversation of this turn' : "Show this turn's work"}</span>
    </article>
  )
})
