import type { ArchiveState } from '../../core/sessions/archive'

const Warn = () => <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 1.5 L15 14 H1 Z" /></svg>

/** An archived session is read-only here; Restore brings it back to the list. */
export function ArchivedNotice({ state, onRestore }: { state: ArchiveState; onRestore: () => void }) {
  const restoring = state.phase === 'pending' && !state.to
  return (
    <div className="notice" role="status" style={{ margin: '16px 32px 0', flexShrink: 0 }}>
      <span className="warn" style={{ display: 'flex', marginTop: 4 }}><Warn /></span>
      <div className="grow col-4">
        <div className="t-label">This session is archived.</div>
        <div className="muted">You can read it and open its files. To continue here, restore it first; it then returns to the session list.</div>
      </div>
      <button type="button" className="btn btn-sm" disabled={restoring} onClick={onRestore}>
        {restoring && <span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />}
        {restoring ? 'Restoring…' : 'Restore session'}
      </button>
    </div>
  )
}

/** Why an archive or restore didn't happen, or that it couldn't be confirmed. */
export function archiveProblem(state: ArchiveState): string | null {
  if (state.phase === 'unknown') return "Couldn't confirm the change. The session list shows where it stands."
  if (state.phase === 'refused' || state.phase === 'failed') return state.error.message
  return null
}
