import { useId } from 'react'
import { formatSize } from '../../core/files/format'

const FIXED = { position: 'fixed', zIndex: 10 } as const

/** A file over the download limit: all of it, only its start, or nothing. Cancel has the focus; Escape cancels. */
export function DownloadConfirm({ name, size, limit, onAll, onStart, onCancel }: {
  name: string
  size: number
  limit: number
  onAll: () => void
  onStart: () => void
  onCancel: () => void
}) {
  const id = useId()
  return (
    <div className="scrim" style={FIXED}>
      <div className="dialog" role="dialog" aria-modal="true" aria-labelledby={id} onKeyDown={(e) => { if (e.key === 'Escape') onCancel() }}>
        <div className="dialog-body">
          <h2 id={id} className="t-head">{name} is {formatSize(size)}. Download it all?</h2>
          <p className="muted">It is fetched in checked parts while this page stays open, and kept in the browser's memory until it is saved.</p>
          <p className="t-meta">Only the first {formatSize(limit)} is saved as {name}.partial.</p>
        </div>
        <div className="dialog-actions">
          <button type="button" className="btn" autoFocus onClick={onCancel}>Cancel</button>
          <button type="button" className="btn" onClick={onStart}>Only the first {formatSize(limit)}</button>
          <button type="button" className="btn btn-primary" onClick={onAll}>Download all</button>
        </div>
      </div>
    </div>
  )
}
