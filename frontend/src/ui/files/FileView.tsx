import { useState } from 'react'
import { inlineImagePath } from '../../core/api/files'
import type { FileView as File } from '../../core/files/browser'
import type { ChunkedDownload } from '../../core/files/chunked'
import { formatFileSize, formatFileTime } from '../../core/files/format'
import { parent } from '../../core/files/paths'
import { IMAGE_PREVIEW_LIMIT, prettyJson, TEXT_PREVIEW_LIMIT } from '../../core/files/preview'
import { isSitePage } from '../../core/files/site'
import type { RowAttachment } from '../../core/transcript/messages'
import { useStore } from '../bind/core'
import { AppLink } from '../kit/AppLink'
import { ChevronLeft } from '../kit/icons'
import { ImageViewer } from '../session/ImageViewer'
import { Markdown } from '../session/Markdown'
import { useLayout } from '../shell/layout'
import { TextView } from './TextView'
import { useCopy } from './useCopy'

const NOTE = { margin: 0 } as const

function ImagePreview({ path, name, size, onDownload }: { path: string; name: string; size: number | null; onDownload: () => void }) {
  const [large, setLarge] = useState(false)
  const [broken, setBroken] = useState(false)
  if (size !== null && size > IMAGE_PREVIEW_LIMIT) return <p className="muted" style={NOTE}>Too large to preview (over {formatFileSize(IMAGE_PREVIEW_LIMIT)}). Download it instead.</p>
  if (broken) return <p className="muted" role="alert" style={NOTE}>Couldn't show this image. Download it instead.</p>
  const src = inlineImagePath(path)
  // The viewer gets no download address: its Download is the page's checked one.
  const image: RowAttachment = { key: path, kind: 'image', name, mediaType: '', size, view: src, download: '' }
  return (
    <>
      <button type="button" className="files-image" aria-label={`Open ${name} large`} onClick={() => setLarge(true)}>
        <img src={src} alt={name} decoding="async" onError={() => setBroken(true)} />
      </button>
      {large ? <ImageViewer images={[image]} at={0} onStep={() => undefined} onClose={() => setLarge(false)} onDownload={onDownload} /> : null}
    </>
  )
}

function Body({ file, mode, onDownload }: { file: File; mode: 'rendered' | 'source'; onDownload: () => void }) {
  if (file.phase === 'link') return <p className="muted" style={NOTE}>{file.name} is a link. Links aren't followed here, so it isn't shown.</p>
  if (file.phase === 'loading') return <p className="t-meta" role="status" style={NOTE}>Loading the file…</p>
  if (file.phase === 'failed') return <p className="muted" role="alert" style={NOTE}>Couldn't show this file. {file.problem.text}</p>
  if (file.kind === 'image') return <ImagePreview path={file.path} name={file.name} size={file.entry?.size ?? null} onDownload={onDownload} />
  const text = file.text
  if (!text) return null
  if (text.isBinary) return <p className="muted" style={NOTE}>This file isn't text. Download it to open it.</p>
  const cut = text.truncated ? <p className="t-meta" style={NOTE}>Only the first {formatFileSize(TEXT_PREVIEW_LIMIT)} is shown. Download it for the whole file.</p> : null
  if (file.kind === 'markdown' && mode === 'rendered') {
    return <><div className="files-markdown" role="document" aria-label={`${file.name}, rendered`}><Markdown text={text.content} links="inert" /></div>{cut}</>
  }
  if (file.kind === 'json') {
    const json = prettyJson(text.content, text.truncated)
    return (
      <>
        {json.note === 'invalid' ? <p className="t-meta" style={NOTE}>Shown as written: this isn't valid JSON.</p> : null}
        <TextView text={json.text} path={file.path} />
        {cut}
      </>
    )
  }
  return <><TextView text={text.content} path={file.path} />{cut}</>
}

/**
 * The shown file: its name and facts, Download and Copy path, and the file
 * itself in the way that suits it. How a download goes is the page's.
 *
 * `siteUrl`, when the page has one, is this file's page on the preview
 * origin — a real link, so the browser opens it in a tab of its own with no
 * script and no popup blocker involved. It is absent for a file that is not
 * a page, and while no origin can be minted (FilesPage decides).
 */
export function FileView({ file, download, onDownload = (p) => void download.start(p), siteUrl }: {
  file: File
  download: ChunkedDownload
  /** Starts a download of this file; the page passes its own to know which button asked. */
  onDownload?: (path: string) => void
  /** This file's page on the preview origin, when it has one. */
  siteUrl?: string
}) {
  const { slim } = useLayout()
  const d = useStore(download)
  const [mode, setMode] = useState<'rendered' | 'source'>('source')
  const { copy, said } = useCopy(file.path)
  const entry = file.phase === 'link' ? null : file.entry
  const lines = file.phase === 'ready' && file.text && !file.text.isBinary ? `${file.text.linesRead} ${file.text.linesRead === 1 ? 'line' : 'lines'}` : ''
  const meta = [formatFileSize(entry?.size ?? null), lines, formatFileTime(entry?.mtime ?? null)].filter(Boolean).join(' · ')
  const running = d.phase === 'preparing' || d.phase === 'running'
  const markdown = file.phase !== 'link' && file.kind === 'markdown' && file.phase === 'ready'
  return (
    <section className="editor" aria-label={`File ${file.name}`}>
      <div className="page-head">
        {slim ? (
          <AppLink to={{ page: 'files', path: parent(file.path) }} className="btn btn-sm btn-quiet">
            <ChevronLeft />Files
          </AppLink>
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
          {siteUrl && isSitePage(file.name) ? <a className="btn btn-sm" href={siteUrl} target="_blank" rel="noopener noreferrer" aria-label={`Open ${file.name} in a new tab`}>Open in new tab</a> : null}
          {file.phase === 'link' ? null : <button type="button" className="btn btn-sm" disabled={running} onClick={() => onDownload(file.path)}>Download</button>}
          <button type="button" className="btn btn-sm" onClick={() => void copy()}>Copy path</button>
        </span>
      </div>
      <div className="editor-body" style={{ gap: 12 }}><Body file={file} mode={mode} onDownload={() => { if (!running) onDownload(file.path) }} /></div>
      <div className="editor-actions" style={{ minHeight: 0, display: said ? undefined : 'none' }}>
        <span className="t-meta grow">{said}</span>
        <span className="files-live" role="status" aria-live="polite">{said}</span>
      </div>
    </section>
  )
}
