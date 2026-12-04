import { Warn } from '../settings/icons'

/** After a change is saved: running channels keep the settings Seal started with. */
export function RestartNotice() {
  return (
    <div className="editor-result">
      <div className="notice" role="status" style={{ maxWidth: 640 }}>
        <span className="warn" style={{ display: 'flex', height: 20, alignItems: 'center' }}><Warn /></span>
        <span className="col-4 grow">
          <span className="strong">Takes effect after Seal restarts</span>
          <span className="muted">Running channels keep the settings they started with until whoever runs this server restarts Seal.</span>
        </span>
      </div>
    </div>
  )
}
