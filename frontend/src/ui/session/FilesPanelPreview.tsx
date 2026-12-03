import { useState } from 'react'
import type { DownloadState } from '../../core/files/download'
import { formatSize } from '../../core/files/format'
import type { FileState } from '../../core/files/panel'
import { useStore } from '../bind/core'
import { copyText } from '../platform/clipboard'
import type { Store } from '../../core/store'

const PRE = { margin: 0, padding: '12px 16px', lineHeight: '20px', background: 'var(--sunken)', overflow: 'auto', maxHeight: 360, whiteSpace: 'pre' } as const
const BAR = { padding: '12px 16px', borderTop: '1px solid var(--line)', flexWrap: 'wrap' } as const

function downloadNote(d: DownloadState, path: string): string {
  if (d.phase === 'idle' || d.path !== path) return ''
  if (d.phase === 'pending') return 'Downloading…'
  if (d.phase === 'failed') return `Download failed: ${d.message}`
  return d.truncated ? 'Downloaded the first part only: the file is larger than Seal sends.' : 'Downloaded.'
}

/** The shown file: its text (never rendered as HTML or Markdown), Download and Copy path. */
export function FilesPanelPreview({ file, download, onDownload }: {
  file: FileState
  download: Store<DownloadState>
  onDownload: (path: string) => void
}) {
  const d = useStore(download)
  const [copied, setCopied] = useState<{ path: string; ok: boolean } | null>(null)
  const copy = async () => setCopied({ path: file.path, ok: await copyText(file.path) })
  const meta = file.phase === 'ready'
    ? [formatSize(file.size), file.text.isBinary ? 'not text' : `${file.text.linesRead} ${file.text.linesRead === 1 ? 'line' : 'lines'} · text`].filter(Boolean).join(' · ')
    : ''
  const note = [
    downloadNote(d, file.path),
    copied?.path === file.path ? (copied.ok ? 'Path copied.' : "Couldn't copy: the browser refused.") : '',
  ].filter(Boolean).join(' ')
  return (
    <section className="card" style={{ margin: '16px 16px 0', flexShrink: 0 }} aria-label={`File ${file.name}`}>
      <div className="row" style={{ padding: '8px 16px', borderBottom: '1px solid var(--line)' }}>
        <span className="t-label clip">{file.name}</span><span className="t-meta nowrap">{meta}</span>
      </div>
      {file.phase === 'loading' ? <p className="t-meta" role="status" style={{ padding: '12px 16px', margin: 0 }}>Loading the file…</p>
        : file.phase === 'failed' ? <p className="t-meta" role="alert" style={{ padding: '12px 16px', margin: 0 }}>Could not show this file: {file.message}</p>
        : file.text.isBinary ? <p className="t-meta" style={{ padding: '12px 16px', margin: 0 }}>This file isn't text. Download it to open it.</p>
        : <pre className="mono muted" style={PRE} tabIndex={0} aria-label={`Text of ${file.name}`}>{file.text.content}</pre>}
      <div className="row" style={BAR}>
        <button type="button" className="btn btn-sm" disabled={d.phase === 'pending'} onClick={() => onDownload(file.path)}>Download</button>
        <button type="button" className="btn btn-sm" onClick={() => void copy()}>Copy path</button>
        <span className="t-meta push">{file.phase === 'ready' && file.text.truncated ? 'Only the start is shown.' : ''}</span>
      </div>
      <p className="t-meta" role="status" style={{ padding: note ? '0 16px 12px' : 0, margin: 0 }}>{note}</p>
    </section>
  )
}
