import { newBelowText } from '../../core/transcript/newBelow'

const Dot = () => (
  <svg width="8" height="8" viewBox="0 0 8 8" fill="currentColor" aria-hidden="true"><circle cx="4" cy="4" r="4" /></svg>
)

const Down = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}>
    <path d="M3 6 L8 11 L13 6" />
  </svg>
)

/** In its own space beside the reading column: how much is new below, and the way back to it. */
export function JumpToLatest({ fresh, onJump }: { fresh: number; onJump: () => void }) {
  return (
    <div className="jump">
      {fresh > 0 ? <span className="pill pill-acc" role="status"><Dot />{newBelowText(fresh)}</span> : null}
      <button type="button" className="btn btn-sm" onClick={onJump}><Down />Jump to latest</button>
    </div>
  )
}
