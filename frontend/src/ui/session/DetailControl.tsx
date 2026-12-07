import { useId } from 'react'
import { HINTS, LEVELS, type Detail } from '../../core/transcript/detail'
import { useStore } from '../bind/core'

// Read by assistive technology only, never drawn. Inline, like the transcript's own UNSEEN
// object: the stylesheet has no visually-hidden utility, and `hidden`/`display:none` would
// remove the hints from assistive technology as well as from sight.
const UNSEEN = { position: 'absolute', width: 1, height: 1, overflow: 'hidden', clip: 'rect(0 0 0 0)', whiteSpace: 'nowrap' } as const

/**
 * How much of the transcript to show: three numbered positions on one scale, from
 * less detail to more.
 *
 * Numbered buttons rather than a slider, so every position is exactly reachable by
 * keyboard and by touch. The ends are labelled in words, in DOM order, so the
 * direction survives wrapping and is never carried by shape or colour alone. Each
 * position has a short accessible *name* (`1 of 3`) and its own hint as a
 * *description*, on hover as well.
 *
 * A thin view: the level in, `choose` out.
 */
export function DetailControl({ detail, disabled = false }: { detail: Detail; disabled?: boolean }) {
  const { level } = useStore(detail)
  const id = useId()
  return (
    <div className="row" role="group" aria-label="Detail, less to more" style={{ gap: 8, flexWrap: 'wrap', alignItems: 'center' }}>
      <span className="t-meta nowrap">Less detail</span>
      <span className="row" style={{ gap: 4 }}>
        {Array.from({ length: LEVELS }, (_, i) => i + 1).map((n) => (
          <button
            key={n}
            type="button"
            className={`chip${level === n ? ' is-active' : ''}`}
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
      </span>
      <span className="t-meta nowrap">More detail</span>
      {Array.from({ length: LEVELS }, (_, i) => i + 1).map((n) => (
        <span key={n} id={`${id}-hint-${n}`} data-hint={n} style={UNSEEN}>{HINTS[n - 1]}</span>
      ))}
    </div>
  )
}
