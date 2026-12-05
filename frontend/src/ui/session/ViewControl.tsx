import { useId } from 'react'
import type { ViewMode } from '../../core/transcript/openness'

// Read by assistive technology only; the meaning of the two views must not
// depend on hovering a title.
const HINT = { position: 'absolute', width: 1, height: 1, overflow: 'hidden', clip: 'rect(0 0 0 0)', whiteSpace: 'nowrap' } as const

/**
 * Chooses how much of the session to show: Readable, an outline of what people
 * wrote and how each turn ended, or Everything, every row opened.
 *
 * Two buttons rather than one cycling toggle: the current view reads at a
 * glance, and either is one click away. A click on the view already shown
 * reports nothing, so it can never leave the page in a state it was not in.
 */
export function ViewControl({ mode, onChange, beforeChange }: {
  mode: ViewMode
  onChange: (mode: ViewMode) => void
  /**
   * Called before the view changes, while the rows it measures are still on the
   * page. The transcript uses it to remember the reader's place: a layout
   * effect cannot, because by then it would measure the new rows.
   */
  beforeChange?: () => void
}) {
  const hint = useId()
  const pick = (next: ViewMode) => {
    if (next === mode) return
    beforeChange?.()
    onChange(next)
  }
  return (
    <>
      <span className="row push" role="group" aria-label="How much of the session to show" aria-describedby={hint} style={{ gap: 4 }}>
        <button
          type="button"
          className={`chip${mode === 'readable' ? ' is-active' : ''}`}
          aria-pressed={mode === 'readable'}
          title="Only your messages and each turn's final reply"
          onClick={() => pick('readable')}
        >
          Readable
        </button>
        <button
          type="button"
          className={`chip${mode === 'everything' ? ' is-active' : ''}`}
          aria-pressed={mode === 'everything'}
          title="Every row, opened"
          onClick={() => pick('everything')}
        >
          Everything
        </button>
      </span>
      <span id={hint} style={HINT}>
        Readable shows only your messages and each turn&apos;s final reply. Everything shows every row, opened.
      </span>
    </>
  )
}
