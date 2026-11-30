import { newBelowText } from '../../core/transcript/newBelow'

const Dot = () => (
  <svg width="8" height="8" viewBox="0 0 8 8" fill="currentColor" aria-hidden="true"><circle cx="4" cy="4" r="4" /></svg>
)

const Down = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}>
    <path d="M3 6 L8 11 L13 6" />
  </svg>
)

// The pill is a button here; it keeps the pill's own look.
const PILL_BUTTON = { border: 'none', fontFamily: 'inherit' }

/**
 * In its own space beside the reading column: how much is new below, which
 * takes the reader to the first new message, and the way to the end.
 */
export function JumpToLatest({ fresh, onFresh, onJump }: { fresh: number; onFresh: () => void; onJump: () => void }) {
  return (
    <div className="jump">
      {fresh > 0 ? (
        <span role="status">
          <button type="button" className="pill pill-acc" style={PILL_BUTTON} onClick={onFresh}><Dot />{newBelowText(fresh)}</button>
        </span>
      ) : null}
      <button type="button" className="btn btn-sm" onClick={onJump}><Down />Jump to latest</button>
    </div>
  )
}
