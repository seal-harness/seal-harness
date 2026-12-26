import { useEffect, useState } from 'react'
import type { FileEntry } from '../../core/api/files'
import { createDownload } from '../../core/files/download'
import { formatClock, formatModified, formatSize } from '../../core/files/format'
import { openFilesPanel, type FolderState } from '../../core/files/panel'
import { crumbs } from '../../core/files/paths'
import { format } from '../../core/routes'
import { usePorts, useStore } from '../bind/core'
import { useLive } from '../bind/live'
import { ChevronRight, WarnTriangle } from '../kit/icons'
import { FilesPanelPreview } from './FilesPanelPreview'
import { saveFile } from './FilesPanelSave'

const ASIDE = { width: 440, flexShrink: 0, display: 'flex', flexDirection: 'column', borderLeft: '1px solid var(--line)', background: 'var(--surface)', overflowY: 'auto' } as const
const TABLE = { margin: '12px 16px 0', flexShrink: 0, borderCollapse: 'separate', borderSpacing: 0, width: 'calc(100% - 32px)' } as const
const HEAD = { padding: '8px 16px', background: 'var(--sunken)', textAlign: 'left' } as const
const CELL = { padding: '8px 16px', borderTop: '1px solid var(--line)', whiteSpace: 'nowrap' } as const
const NAME_BTN = { flexDirection: 'row', alignItems: 'center', gap: 8, padding: 0, border: 'none', boxShadow: 'none' } as const
const CRUMB = { display: 'inline-flex', alignItems: 'center', minHeight: 24, padding: 0, border: 'none', background: 'none', color: 'var(--acc)', textDecoration: 'underline' } as const
const MSG = { padding: '12px 16px', margin: 0 } as const

const CloseIcon = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" aria-hidden="true"><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)

function EntryRow({ e, shown, now, onOpen }: { e: FileEntry; shown: boolean; now: number; onOpen: () => void }) {
  const kind = e.isDir ? 'folder' : e.isSymlink ? 'link' : null
  const label = (
    <span className="grow clip row">
      {e.isDir ? <ChevronRight /> : <span style={{ width: 12, flexShrink: 0 }} />}
      <span className={shown ? 'strong' : undefined}>{e.name}</span>
      {kind ? <span className="t-meta">{kind}</span> : null}
      {shown ? <span className="pill pill-acc">Shown below</span> : null}
    </span>
  )
  return (
    <tr className={shown ? 'is-active' : undefined} aria-current={shown ? 'true' : undefined} style={shown ? { background: 'var(--acc-soft)' } : undefined}>
      <td style={{ ...CELL, maxWidth: 0, width: '100%' }}>
        {e.isSymlink
          ? <span title="Links aren't followed, so they can't be opened here.">{label}</span>
          : <button type="button" className="lrow" style={NAME_BTN} onClick={onOpen}>{label}</button>}
      </td>
      <td className="t-meta" style={CELL}>{e.isDir ? '' : formatSize(e.size)}</td>
      <td className="t-meta" style={CELL}>{formatModified(now, e.mtime)}</td>
    </tr>
  )
}

function Listing({ folder, shownPath, now, onFolder, onFile }: {
  folder: FolderState; shownPath: string | undefined; now: number; onFolder: (name: string) => void; onFile: (name: string) => void
}) {
  if (folder.phase === 'loading') return <p className="t-meta" role="status" style={MSG}>Loading the folder…</p>
  if (folder.phase === 'missing') return <p className="t-meta" style={MSG}>This folder isn't there. A new session's working copy appears once the agent runs its first command.</p>
  if (folder.phase === 'failed') return <p className="t-meta" role="alert" style={MSG}>Could not list this folder: {folder.message}</p>
  if (folder.entries.length === 0) return <p className="t-meta" style={MSG}>This folder is empty.</p>
  return (
    <>
      {folder.warning ? <div className="files-warning" role="status" style={{ marginTop: 12 }}><WarnTriangle /><span>{folder.warning}</span></div> : null}
      <table className="card" style={TABLE}>
        <thead className="t-meta strong">
          <tr><th scope="col" style={{ ...HEAD, width: '100%' }}>Name</th><th scope="col" style={HEAD}>Size</th><th scope="col" style={HEAD}>Modified</th></tr>
        </thead>
        <tbody>
          {folder.entries.map((e) => (
            <EntryRow key={e.name} e={e} now={now} shown={shownPath === `${folder.path}/${e.name}`} onOpen={() => (e.isDir ? onFolder(e.name) : onFile(e.name))} />
          ))}
        </tbody>
      </table>
      {folder.truncated ? <p className="t-meta" style={MSG}>Only the first entries are listed.</p> : null}
    </>
  )
}

/** The session's working copy, read-only: folders, one file's text, Download and Copy path, and the open folder on the Files page. */
export function FilesPanel({ sessionId, id, onClose }: { sessionId: string; id: string; onClose: () => void }) {
  const ports = usePorts()
  const live = useLive()
  const [panel] = useState(() => openFilesPanel(ports, sessionId))
  const [download] = useState(() => createDownload(saveFile))
  useEffect(() => panel.watch(live), [panel, live])
  const { root, folder, file, stale } = useStore(panel)
  const now = ports.clock.now()
  const trail = root.phase === 'ready' && folder ? crumbs(root.path, folder.path) : []
  return (
    <aside id={id} aria-labelledby={`${id}-title`} style={ASIDE}>
      <div className="list-head" style={{ flexShrink: 0 }}>
        <h2 className="t-label grow clip" id={`${id}-title`}>Files in this session's working copy</h2>
        {root.phase === 'ready' ? (
          // A real link, to a new tab: the transcript stays where it is.
          <a className="btn btn-sm" href={format({ page: 'files', path: folder?.path ?? root.path })} target="_blank" rel="noopener noreferrer"
            title="The full Files page: images, any size of download, the folder tree">Open in Files</a>
        ) : null}
        <button type="button" className="btn btn-sm" onClick={panel.refresh}>Refresh</button>
        <button type="button" className="icon-btn" aria-label="Close files panel" onClick={onClose}><CloseIcon /></button>
      </div>
      {root.phase === 'loading' ? <p className="t-meta" role="status" style={MSG}>Finding the session's folder…</p> : null}
      {root.phase === 'failed' ? <p className="t-meta" role="alert" style={MSG}>Could not find the session's folder: {root.message}</p> : null}
      {folder ? (
        <>
          <div className="col-12" style={{ padding: '16px 16px 0' }}>
            <nav className="row" aria-label="Folder" style={{ gap: 4, minHeight: 24, flexWrap: 'wrap' }}>
              {trail.map((c, i) => i === trail.length - 1
                ? <span key={c.path} className="strong" aria-current="page">{c.name}</span>
                : <span key={c.path} className="row" style={{ gap: 4 }}>
                    <button type="button" style={CRUMB} onClick={() => panel.openFolder(c.path)}>{c.name}</button>
                    <span className="faint" aria-hidden="true">/</span>
                  </span>)}
            </nav>
            <div className="t-meta" role="status">
              {folder.phase === 'ready'
                ? `Read-only. As of ${formatClock(folder.asOf)}.${stale ? ' The agent has run a step since, so this may be out of date. Refresh to check.' : ''}`
                : 'Read-only.'}
            </div>
          </div>
          <Listing folder={folder} shownPath={file?.path} now={now} onFolder={(n) => panel.openFolder(`${folder.path}/${n}`)} onFile={panel.openFile} />
        </>
      ) : null}
      {file ? <FilesPanelPreview file={file} download={download} onDownload={(p) => void download.start(p)} /> : null}
    </aside>
  )
}
