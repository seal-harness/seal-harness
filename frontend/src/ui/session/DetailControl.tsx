import { useId } from 'react'
import { HINTS, LEVELS, MOST, type Detail } from '../../core/transcript/detail'
import { useStore } from '../bind/core'

// Read by assistive technology only, never drawn. Inline, like the transcript's own UNSEEN
// object: the stylesheet has no visually-hidden utility, and `hidden`/`display:none` would
// remove the hints from assistive technology as well as from sight.
const UNSEEN = { position: 'absolute', width: 1, height: 1, overflow: 'hidden', clip: 'rect(0 0 0 0)', whiteSpace: 'nowrap' } as const

/**
 * What the whole control is, in words: the direction of the scale, for assistive
 * technology and on hover. The numbers alone would leave "which way is more?" unanswered.
 */
export const DIRECTION = `Position 1 shows the least detail, position ${MOST} shows the most.`

/**
 * How much of the transcript to show: three numbered positions on one scale, from
 * less detail to more.
 *
 * The smallest thing that still reads as a scale, because it sits in the page head
 * beside the session's own controls: three digits in one hairline box. The words that
 * said which way is more detail are not drawn — the head is not the place for them —
 * but nothing is lost to a reader who cannot see: each position keeps its short
 * accessible *name* (`1 of 3`) and its own hint as a *description*, the whole control
 * carries the direction, and every position is exactly reachable by keyboard and touch
 * because each one is a real button.
 *
 * A thin view: the level in, `choose` out.
 */
export function DetailControl({ detail, disabled = false }: { detail: Detail; disabled?: boolean }) {
  const { level } = useStore(detail)
  const id = useId()
  return (
    <div className="detail-scale" role="group" aria-label="Detail, less to more" aria-describedby={`${id}-direction`} title={DIRECTION}>
      {Array.from({ length: LEVELS }, (_, i) => i + 1).map((n) => (
        <button
          key={n}
          type="button"
          className={`detail-scale-btn${level === n ? ' is-current' : ''}`}
          aria-pressed={level === n}
          aria-label={`${n} of ${LEVELS}`}
          aria-describedby={`${id}-hint-${n}`}
          title={HINTS[n - 1]}
          disabled={disabled}
          onClick={() => detail.choose(n)}
        >
          {n}
        </button>
      ))}
      <span id={`${id}-direction`} data-direction style={UNSEEN}>{DIRECTION}</span>
      {Array.from({ length: LEVELS }, (_, i) => i + 1).map((n) => (
        <span key={n} id={`${id}-hint-${n}`} data-hint={n} style={UNSEEN}>{HINTS[n - 1]}</span>
      ))}
    </div>
  )
}
