import type { PointerEvent } from 'react'
import type { FileEntry } from '../../core/api/files'
import { visibleEntries, type BrowserState, type FilesBrowser } from '../../core/files/browser'
import { formatClock, formatFileDate, formatFileSize, formatFileTime } from '../../core/files/format'
import { collapseCrumbs, crumbs } from '../../core/files/paths'
import type { Problem } from '../../core/files/problem'
import { AppLink, appLink } from '../kit/AppLink'
import { ChevronRight, WarnTriangle } from '../kit/icons'
import { CopyIcon, DownloadIcon, FileIcon, FolderIcon, LinkIcon } from './icons'
import { useCopy } from './useCopy'

const PAD = { padding: '12px 16px', margin: 0 } as const
// The right padding keeps one slot at the end of every row, for a file's Download or a folder's arrow, so the columns line up.
const ROW = { flexDirection: 'row', alignItems: 'center', gap: 6, padding: '8px 44px 8px 16px', minHeight: 40 } as const
const CRUMB = { display: 'inline-flex', alignItems: 'center', minHeight: 24, padding: 0, border: 'none', background: 'none', color: 'var(--acc)', textDecoration: 'underline' } as const

const join = (folder: string, name: string) => (folder === '/' ? `/${name}` : `${folder}/${name}`)

/** The full name on hover, only when it is cut short. */
const titleIfCut = (name: string) => (ev: PointerEvent<HTMLElement>) => {
  const el = ev.currentTarget
  if (el.scrollWidth > el.clientWidth) el.title = name
  else el.removeAttribute('title')
}

function EntryRow({ e, folder, now, shown, onDownload, downloading }: {
  e: FileEntry; folder: string; now: number; shown: boolean; onDownload?: (path: string) => void; downloading: boolean
}) {
  const path = join(folder, e.name)
  const body = (
    <>
      <span className="faint" style={{ display: 'flex' }}>{e.isDir ? <FolderIcon /> : e.isSymlink ? <LinkIcon /> : <FileIcon />}</span>
      <span className={`files-name grow clip${shown ? ' strong' : ''}`} onPointerEnter={titleIfCut(e.name)}>{e.name}</span>
      {e.isSymlink ? <span className="pill">link, not followed</span> : null}
      <span className="t-meta files-size">{e.isSymlink ? '' : e.isDir ? <span className="files-live">folder</span> : formatFileSize(e.size)}</span>
      <span className="t-meta files-date" title={e.isSymlink ? undefined : formatFileTime(e.mtime) || undefined}>{e.isSymlink ? '' : formatFileDate(now, e.mtime)}</span>
      {e.isDir ? <span className="faint files-row-end"><ChevronRight /></span> : null}
    </>
  )
  // A link could lead anywhere, so it is listed but never opened.
  if (e.isSymlink) return <div className="lrow" style={ROW} title="Links aren't followed, so they can't be opened here.">{body}</div>
  const saves = !e.isDir && onDownload !== undefined
  return (
    <div className="files-row">
      <a className={`lrow${shown ? ' is-active' : ''}`} style={ROW} aria-current={shown ? 'true' : undefined} {...appLink({ page: 'files', path })}>
        {body}
      </a>
      {saves ? (
        <button type="button" className="icon-btn files-row-download" aria-label={`Download ${e.name}`} title={`Download ${e.name}`}
          disabled={downloading} onClick={() => onDownload(path)}><DownloadIcon /></button>
      ) : null}
    </div>
  )
}

function FolderProblem({ problem, onRetry }: { problem: Problem; onRetry: () => void }) {
  return (
    <div className="col" style={{ padding: 16 }} role="alert">
      <span className="t-label">{problem.kind === 'missing' ? "This folder isn't there any more." : problem.text}</span>
      {problem.kind === 'off' ? <span className="muted">Whoever runs this Seal can switch them on in its gateway settings.</span> : null}
      {/* `machine` is here too: the execution machine did not answer, so the
          location was never judged. A retry is the one useful thing to offer. */}
      <span className="row" style={{ marginTop: 8 }}>
        {problem.kind === 'unreachable' || problem.kind === 'machine' || problem.kind === 'other' ? <button type="button" className="btn btn-sm" onClick={onRetry}>Try again</button> : null}
        {problem.kind === 'missing' || problem.kind === 'blocked' || problem.kind === 'denied'
          ? <AppLink to={{ page: 'files' }} className="btn btn-sm">Go to your home folder</AppLink> : null}
      </span>
    </div>
  )
}

/**
 * The list column: where the page is, and what that folder holds. On a
 * narrow window, `onShowTree` offers the folder tree; with `onDownload` each
 * file row has its own Download, off while `downloading`.
 */
export function FolderColumn({ state, browser, onRefresh = browser.refresh, onShowTree, onDownload, downloading = false, onPreview }: {
  state: BrowserState
  browser: FilesBrowser
  onRefresh?: () => void
  onShowTree?: () => void
  onDownload?: (path: string) => void
  downloading?: boolean
  /** Opens the static site preview for this folder; absent when it can't be offered. */
  onPreview?: () => void
}) {
  const { folder, file, showHidden } = state
  const listed = folder.phase === 'ready' ? folder : folder.phase === 'loading' ? folder.previous : null
  const path = folder.phase === 'ready' ? folder.path : folder.path ?? listed?.path ?? null
  const entries = listed ? visibleEntries(listed.entries, showHidden) : []
  const { copy, said } = useCopy(path ?? '')
  const trail = path ? collapseCrumbs(crumbs('/', path), 5) : []
  return (
    <section className="list" aria-label="Folder" data-loaded={listed !== null || folder.phase === 'failed'}>
      <div className="list-head">
        <h2 className="t-head">Files</h2>
        {folder.phase === 'ready' ? <span className="t-meta">{entries.length}</span> : null}
        <span className="row push" style={{ gap: 8 }}>
          {onShowTree ? <button type="button" className="btn btn-sm" onClick={onShowTree}>Folders</button> : null}
          {onPreview ? <button type="button" className="btn btn-sm" onClick={onPreview}>Preview site</button> : null}
          <button type="button" className="btn btn-sm" onClick={onRefresh}>Refresh</button>
        </span>
      </div>
      {path ? (
        <div className="col" style={{ padding: '12px 16px', gap: 4, borderBottom: '1px solid var(--line)' }}>
          <div className="row" style={{ gap: 8, alignItems: 'flex-start' }}>
            <nav className="row grow" aria-label="Folder path" style={{ gap: 4, minHeight: 24, flexWrap: 'wrap', minWidth: 0 }}>
              {trail.map((c, i) => i === trail.length - 1
                ? <span key={c.path} className="strong" aria-current="page" style={{ overflowWrap: 'anywhere' }}>{c.name}</span>
                : <span key={`${c.name}${c.path}`} className="row" style={{ gap: 4 }}>
                    <a style={CRUMB} title={c.path} {...appLink({ page: 'files', path: c.path })}>{c.name}</a>
                    {c.name === '/' ? null : <span className="faint" aria-hidden="true">/</span>}
                  </span>)}
            </nav>
            <button type="button" className="icon-btn" style={{ width: 24, height: 24 }} aria-label="Copy folder path" title={path} onClick={() => void copy()}><CopyIcon /></button>
          </div>
          <div className="row" style={{ gap: 12 }}>
            <span className="t-meta grow" role="status">
              {said || (folder.phase === 'loading' ? 'Loading the folder…' : folder.phase === 'ready' ? `As of ${formatClock(folder.asOf)}.` : '')}
            </span>
            <label className="check t-meta">
              <input type="checkbox" checked={showHidden} onChange={(e) => browser.setShowHidden(e.target.checked)} />Show hidden
            </label>
          </div>
        </div>
      ) : null}
      {listed?.warning && folder.phase !== 'failed' ? (
        <div className="files-warning" role="status"><WarnTriangle /><span>{listed.warning}</span></div>
      ) : null}
      {folder.phase === 'failed' ? <FolderProblem problem={folder.problem} onRetry={onRefresh} />
        : !listed ? <p className="t-meta" role="status" style={PAD}>Files appear here when they load</p>
        : (
          <div className="col" style={{ gap: 0, opacity: folder.phase === 'loading' ? 0.5 : undefined }} aria-busy={folder.phase === 'loading' || undefined}>
            {entries.map((e) => <EntryRow key={e.name} e={e} folder={listed.path} now={listed.asOf} shown={file?.path === join(listed.path, e.name)} onDownload={onDownload} downloading={downloading} />)}
            {listed.entries.length === 0 ? <p className="t-meta" style={PAD}>This folder is empty.</p>
              : entries.length === 0 ? <p className="t-meta" style={PAD}>Only hidden files here. Turn on Show hidden to see them.</p> : null}
            {listed.truncated ? <p className="t-meta" style={PAD}>Only the first 10,000 entries are listed.</p> : null}
          </div>
        )}
    </section>
  )
}
