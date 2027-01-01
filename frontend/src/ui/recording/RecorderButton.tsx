import { useEffect, useRef } from 'react'
import { useStore } from '../bind/core'
import { IdleDot } from '../kit/icons'
import { elapsedText } from '../../core/sessions/model'
import { useRecorder } from './context'

const RecordGlyph = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true" style={{ flexShrink: 0 }}>
    <circle cx="8" cy="8" r="5" />
  </svg>
)

/**
 * The record control in the top bar, and nothing else: the sentence about what it
 * cannot do is a band beside the header, which `TopBar` renders.
 *
 * While recording the record button is not in the DOM at all — a Stop group stands
 * in its place — so its accessible name stays "Record a video" for as long as it
 * exists, and the state is said by its own controls.
 */
export function RecorderButton() {
  const { recorder, facts } = useRecorder()
  const state = useStore(recorder)
  const stopRef = useRef<HTMLButtonElement>(null)
  const recording = state.s === 'recording'

  // The record button leaves the DOM as Stop arrives, which would drop focus to
  // the page body; Stop takes it instead.
  useEffect(() => {
    if (recording) stopRef.current?.focus()
  }, [recording])

  if (state.s === 'recording') {
    return (
      <span className="row">
        <span className="bad" style={{ display: 'flex' }} aria-hidden="true"><IdleDot /></span>
        <span className="t-meta bad strong nowrap">Recording.</span>
        <time className="t-meta muted nowrap" data-clock="" aria-hidden="true">{elapsedText(state.elapsedMs)}</time>
        <button ref={stopRef} type="button" className="btn btn-sm" aria-label="Stop recording"
          disabled={state.stopping} onClick={() => void recorder.stop()}>Stop</button>
      </span>
    )
  }

  return (
    <button type="button" className="btn btn-sm" aria-label="Record a video"
      aria-busy={state.s === 'pick'} disabled={state.s === 'pick'}
      onClick={() => void recorder.start(facts())}>
      <RecordGlyph />Record
    </button>
  )
}
