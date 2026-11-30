import type { TranscriptView } from '../../core/transcript/session'
import { MessageRow } from './MessageRow'

const SPIN = { width: 12, height: 12 }
const EMPTY = { justifyContent: 'flex-start', padding: 0 }

const Cross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
    <path d="M4 4 L12 12 M12 4 L4 12" />
  </svg>
)

function Failed({ message, onRetry }: { message: string; onRetry: () => void }) {
  return (
    <div className="fail msg" role="alert">
      <div className="fail-head">
        <span className="mark mark-bad" role="img" aria-label="Failed"><Cross /></span>
        <span className="t-head">Could not load messages</span>
      </div>
      <div className="fail-body">
        <div>{message}</div>
        <div className="muted">Loading again changes nothing.</div>
      </div>
      <div className="fail-actions">
        <button type="button" className="btn btn-sm btn-primary" onClick={onRetry}>Try again</button>
      </div>
    </div>
  )
}

export function Transcript({ view, agent, onRetry }: { view: TranscriptView; agent: string; onRetry: () => void }) {
  return (
    <section className="transcript" aria-label="Messages" aria-busy={view.phase === 'loading' || undefined}>
      {view.phase === 'loading' ? (
        <span className="result is-working" role="status">
          <span className="spin" aria-hidden="true" style={SPIN} />
          Loading messages…
        </span>
      ) : view.phase === 'failed' ? (
        <Failed message={view.message} onRetry={onRetry} />
      ) : view.rows.length === 0 ? (
        <div className="empty" style={EMPTY}><span className="muted">No messages yet.</span></div>
      ) : (
        view.rows.map((row) => <MessageRow key={row.key} row={row} agent={agent} />)
      )}
    </section>
  )
}
