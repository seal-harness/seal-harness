import type { OlderState } from '../../core/transcript/session'

const SPIN = { width: 12, height: 12 }

const Cross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}>
    <path d="M4 4 L12 12 M12 4 L4 12" />
  </svg>
)

/**
 * The one line above the transcript, in space that is always kept free:
 * earlier messages loading, failing to load, or the start of the session.
 */
const Up = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}>
    <path d="M3 10 L8 5 L13 10" />
  </svg>
)

/** With `onStart`, a way back to the very start of the session. */
export function EdgeLine({ older, atStart, onRetry, onStart }: { older: OlderState; atStart: boolean; onRetry: () => void; onStart?: () => void }) {
  if (older === 'loading') {
    return (
      <div className="topline" role="status">
        <span className="spin" aria-hidden="true" style={SPIN} />
        <span>Loading earlier messages…</span>
      </div>
    )
  }
  if (older === 'failed') {
    return (
      <div className="topline" role="status">
        <span className="bad" style={{ display: 'flex' }}><Cross /></span>
        <span>Couldn't load earlier messages. What you're reading hasn't moved.</span>
        <span className="push" />
        <button type="button" className="btn btn-xs" aria-label="Try loading earlier messages again" onClick={onRetry}>Try again</button>
      </div>
    )
  }
  if (older === 'start' && atStart) {
    return <div className="topline" role="status"><span>Start of session</span></div>
  }
  if (onStart) {
    return (
      <div className="topline">
        <span className="push" />
        <button type="button" className="btn btn-xs" onClick={onStart}><Up />Go to start</button>
      </div>
    )
  }
  return null
}
