import { useState } from 'react'
import { inlineImagePath } from '../../core/api/files'
import type { FileView as File } from '../../core/files/browser'
import { describeDownload, type ChunkedDownload } from '../../core/files/chunked'
import { formatModified, formatSize } from '../../core/files/format'
import { parent } from '../../core/files/paths'
import { IMAGE_PREVIEW_LIMIT, prettyJson } from '../../core/files/preview'
import type { RowAttachment } from '../../core/transcript/messages'
import { useStore } from '../bind/core'
import { ChevronLeft } from '../kit/icons'
import { ImageViewer } from '../session/ImageViewer'
import { Markdown } from '../session/Markdown'
import { useLayout } from '../shell/layout'
import { navigate } from '../shell/router'
import { useCopy } from './useCopy'

const PRE = { margin: 0, padding: '12px 16px', lineHeight: '20px', background: 'var(--sunken)', borderRadius: 8, overflow: 'auto', whiteSpace: 'pre' } as const
const NOTE = { margin: 0 } as const

function Pre({ text, name }: { text: string; name: string }) {
  return <pre className="mono" style={PRE} tabIndex={0} aria-label={`Text of ${name}`}>{text}</pre>
}

function ImagePreview({ path, name, size }: { path: string; name: string; size: number | null }) {
  const [large, setLarge] = useState(false)
  const [broken, setBroken] = useState(false)
  if (size !== null && size > IMAGE_PREVIEW_LIMIT) return <p className="muted" style={NOTE}>Too large to preview (over 32 MB). Download it instead.</p>
  if (broken) return <p className="muted" role="alert" style={NOTE}>Couldn't show this image. Download it instead.</p>
  const src = inlineImagePath(path)
  const image: RowAttachment = { key: path, kind: 'image', name, mediaType: '', size, view: src, download: src }
  return (
    <>
      <button type="button" className="files-image" aria-label={`Open ${name} large`} onClick={() => setLarge(true)}>
        <img src={src} alt={name} decoding="async" onError={() => setBroken(true)} />
      </button>
      {large ? <ImageViewer images={[image]} at={0} onStep={() => undefined} onClose={() => setLarge(false)} /> : null}
    </>
  )
}

function Body({ file, mode }: { file: File; mode: 'rendered' | 'source' }) {
  if (file.phase === 'link') return <p className="muted" style={NOTE}>{file.name} is a link. Links aren't followed here, so it isn't shown.</p>
  if (file.phase === 'loading') return <p className="t-meta" role="status" style={NOTE}>Loading the file…</p>
  if (file.phase === 'failed') return <p className="muted" role="alert" style={NOTE}>Couldn't show this file. {file.problem.text}</p>
  if (file.kind === 'image') return <ImagePreview path={file.path} name={file.name} size={file.entry?.size ?? null} />
  const text = file.text
  if (!text) return null
  if (text.isBinary) return <p className="muted" style={NOTE}>This file isn't text. Download it to open it.</p>
  const cut = text.truncated ? <p className="t-meta" style={NOTE}>Only the first 128 kB is shown. Download it for the whole file.</p> : null
  if (file.kind === 'markdown' && mode === 'rendered') {
    return <><div className="files-markdown" role="document" aria-label={`${file.name}, rendered`}><Markdown text={text.content} /></div>{cut}</>
  }
  if (file.kind === 'json') {
    const json = prettyJson(text.content, text.truncated)
    return (
      <>
        {json.note === 'invalid' ? <p className="t-meta" style={NOTE}>Shown as written: this isn't valid JSON.</p> : null}
        <Pre text={json.text} name={file.name} />
        {cut}
      </>
    )
  }
  return <><Pre text={text.content} name={file.name} />{cut}</>
}

/** The shown file: its name and facts, Download and Copy path, and the file itself in the way that suits it. */
export function FileView({ file, download, now }: { file: File; download: ChunkedDownload; now: number }) {
  const { slim } = useLayout()
  const d = useStore(download)
  const [mode, setMode] = useState<'rendered' | 'source'>('rendered')
  const { copy, said } = useCopy(file.path)
  const entry = file.phase === 'link' ? null : file.entry
  const lines = file.phase === 'ready' && file.text && !file.text.isBinary ? `${file.text.linesRead} ${file.text.linesRead === 1 ? 'line' : 'lines'}` : ''
  const meta = [formatSize(entry?.size ?? null), lines, formatModified(now, entry?.mtime ?? null)].filter(Boolean).join(' · ')
  const running = d.phase === 'preparing' || d.phase === 'running'
  const note = describeDownload(d)
  const markdown = file.phase !== 'link' && file.kind === 'markdown' && file.phase === 'ready'
  return (
    <section className="editor" aria-label={`File ${file.name}`}>
      <div className="page-head">
        {slim ? (
          <button type="button" className="btn btn-sm btn-quiet" onClick={() => navigate({ page: 'files', path: parent(file.path) })}>
            <ChevronLeft />Files
          </button>
        ) : null}
        <h2 className="t-head clip" title={file.path}>{file.name}</h2>
        <span className="t-meta nowrap">{meta}</span>
        <span className="row push" style={{ gap: 8, flexWrap: 'wrap' }}>
          {markdown ? (
            <span className="row" role="group" aria-label="Show Markdown" style={{ gap: 4 }}>
              <button type="button" className={`chip${mode === 'rendered' ? ' is-active' : ''}`} aria-pressed={mode === 'rendered'} onClick={() => setMode('rendered')}>Rendered</button>
              <button type="button" className={`chip${mode === 'source' ? ' is-active' : ''}`} aria-pressed={mode === 'source'} onClick={() => setMode('source')}>Source</button>
            </span>
          ) : null}
          {file.phase === 'link' ? null : <button type="button" className="btn btn-sm" disabled={running} onClick={() => void download.start(file.path)}>Download</button>}
          <button type="button" className="btn btn-sm" onClick={() => void copy()}>Copy path</button>
        </span>
      </div>
      <div className="editor-body" style={{ gap: 12 }}><Body file={file} mode={mode} /></div>
      <div className="editor-actions" style={{ minHeight: 0, display: note || said ? undefined : 'none' }}>
        <span className="t-meta grow" role="status">{[said, note].filter(Boolean).join(' ')}</span>
        {d.phase === 'running' ? <progress className="files-progress" max={d.total || 1} value={d.done} aria-label="Download progress" /> : null}
        {running ? <button type="button" className="btn btn-sm" onClick={download.cancel}>Cancel</button> : null}
        {d.phase === 'failed' && d.canResume ? <button type="button" className="btn btn-sm" onClick={() => void download.resume()}>Try again</button> : null}
      </div>
    </section>
  )
}
