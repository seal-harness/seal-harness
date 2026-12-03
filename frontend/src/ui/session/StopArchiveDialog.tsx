import { useId } from 'react'

const Warn = () => <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 1.5 L15 14 H1 Z" /></svg>

/** Archiving a working session: say what each way of stopping stops and keeps. Cancel has the focus; Escape cancels. */
export function StopArchiveDialog({ title, onStop, onStopAndArchive, onCancel }: {
  title: string
  onStop: () => void
  onStopAndArchive: () => void
  onCancel: () => void
}) {
  const id = useId()
  return (
    <div className="scrim" style={{ position: 'fixed', zIndex: 10 }}>
      <div
        className="dialog"
        role="dialog"
        aria-modal="true"
        aria-labelledby={`${id}-title`}
        aria-describedby={`${id}-desc`}
        onKeyDown={(e) => { if (e.key === 'Escape') onCancel() }}
      >
        <div className="dialog-body">
          <div className="row-12"><span className="warn" role="img" aria-label="Attention" style={{ display: 'flex' }}><Warn /></span><h2 className="t-head" id={`${id}-title`}>Stop before archiving?</h2></div>
          <p id={`${id}-desc`}>"{title}" is working right now. Choose what to stop.</p>
          <div className="card">
            <div className="card-row" style={{ alignItems: 'flex-start' }}><div className="col-4"><span className="t-label">Stop this turn</span>
              <ul className="muted" style={{ paddingLeft: 20 }}>
                <li>Asks Seal to stop the current reply. The session stays in your list.</li>
              </ul></div></div>
            <div className="card-row" style={{ alignItems: 'flex-start' }}><div className="col-4"><span className="t-label">Stop and archive</span>
              <ul className="muted" style={{ paddingLeft: 20 }}>
                <li>Stops the turn the same way, then moves the session to Archived.</li>
                <li>The record and the files are kept.</li>
              </ul></div></div>
          </div>
          <p className="t-meta">Nothing is deleted either way. Work already done isn't undone.</p>
        </div>
        <div className="dialog-actions">
          <button type="button" className="btn" autoFocus onClick={onCancel}>Cancel</button>
          <button type="button" className="btn" onClick={onStop}>Stop this turn</button>
          <button type="button" className="btn btn-danger" onClick={onStopAndArchive}>Stop and archive</button>
        </div>
      </div>
    </div>
  )
}
