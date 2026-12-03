import { announceDownload, describeDownload, type ChunkedDownload } from '../../core/files/chunked'
import { useStore } from '../bind/core'

/**
 * The page's download, wherever the page is: how it goes, Cancel while it
 * runs, Try again when it stopped, and Close once it is over. Nothing while
 * no download runs or one is still being asked about.
 */
export function DownloadBar({ download }: { download: ChunkedDownload }) {
  const d = useStore(download)
  if (d.phase === 'idle' || d.phase === 'confirm') return null
  const running = d.phase === 'preparing' || d.phase === 'running'
  return (
    <div className="editor-actions files-download" role="group" aria-label="Download">
      <span className="t-meta grow">{describeDownload(d)}</span>
      <span className="files-live" role="status" aria-live="polite">{announceDownload(d)}</span>
      {d.phase === 'running' ? <progress className="files-progress" max={d.total || 1} value={d.done} aria-label="Download progress" /> : null}
      {running ? <button type="button" className="btn btn-sm" onClick={download.cancel}>Cancel</button> : null}
      {d.phase === 'failed' && d.canResume ? <button type="button" className="btn btn-sm" onClick={() => void download.resume()}>Try again</button> : null}
      {running ? null : <button type="button" className="btn btn-sm btn-quiet" onClick={download.reset}>Close</button>}
    </div>
  )
}
