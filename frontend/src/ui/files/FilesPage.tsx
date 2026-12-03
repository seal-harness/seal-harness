import { useEffect, useRef, useState } from 'react'
import { openFilesBrowser } from '../../core/files/browser'
import { createChunkedDownload } from '../../core/files/chunked'
import { normalise } from '../../core/files/paths'
import { openFolderTree } from '../../core/files/tree'
import { usePorts, useStore } from '../bind/core'
import { saveBytes } from '../platform/browserPorts'
import { sha256OfBlob } from '../platform/sha256'
import { EditorEmpty, EditorLoading } from '../settings/states'
import { useLayout } from '../shell/layout'
import { navigate } from '../shell/router'
import { DownloadBar } from './DownloadBar'
import { DownloadConfirm } from './DownloadConfirm'
import { FileView } from './FileView'
import { FolderColumn } from './FolderColumn'
import { FolderTree } from './FolderTree'

/**
 * The host's files, read-only: the folder tree from `/`, then a folder's
 * entries beside the file chosen from it. The address is the one source of
 * where the page is; under 800 px the folder and the file are two steps,
 * and the tree opens in place of the folder from its Folders button. A
 * download, started from a row or from the file, is shown under all of it.
 */
export function FilesPage({ path }: { path?: string }) {
  const ports = usePorts()
  const { slim } = useLayout()
  const [browser] = useState(() => openFilesBrowser(ports))
  const [download] = useState(() => createChunkedDownload({ ports, sha256: sha256OfBlob, save: saveBytes }))
  const [tree] = useState(() => openFolderTree(ports))
  const [treeOpen, setTreeOpen] = useState(false)
  useEffect(() => browser.go(path), [browser, path])
  useEffect(() => tree.start(), [tree])
  // Leaving the page stops a download; nothing half-fetched is saved.
  useEffect(() => () => download.cancel(), [download])
  const state = useStore(browser)
  const d = useStore(download)
  const { folder, file } = state
  useEffect(() => tree.setShowHidden(state.showHidden), [tree, state.showHidden])
  // The tree opens down to the folder the page opened on (a file's own folder,
  // the home folder once it is known), once; after that only the person opens
  // and closes folders in it.
  const revealed = useRef(false)
  const opened = folder.phase === 'ready' ? folder.path : folder.phase === 'failed' ? folder.path ?? undefined : undefined
  useEffect(() => {
    if (revealed.current || opened === undefined) return
    revealed.current = true
    tree.reveal(opened)
  }, [tree, opened])
  // The tree holds folders only: a file's own folder is the one marked.
  const selected = folder.path ?? (path === undefined ? null : normalise(path))
  const refresh = () => { browser.refresh(); tree.refresh() }
  // The button that started the download, taken before it is disabled for the
  // lookup, so the size question can give the focus back to it.
  const opener = useRef<HTMLElement | null>(null)
  const startDownload = (p: string) => {
    opener.current = document.activeElement instanceof HTMLElement && document.activeElement !== document.body ? document.activeElement : null
    void download.start(p)
  }
  const step = slim && treeOpen ? 'tree' : file ? 'editor' : 'list'
  return (
    <main className="main files" aria-label="Files">
      <div className="files-body">
        <div className={`steps is-${step}`}>
          <FolderTree tree={tree} showHidden={state.showHidden} selected={selected} visible={!slim || step === 'tree'}
            onOpen={(p) => { setTreeOpen(false); if (p !== path) navigate({ page: 'files', path: p }) }}
            onClose={slim ? () => setTreeOpen(false) : undefined} />
          <FolderColumn state={state} browser={browser} onRefresh={refresh} onShowTree={slim ? () => setTreeOpen(true) : undefined}
            onDownload={startDownload} downloading={d.phase === 'preparing' || d.phase === 'running'} />
          {file ? <FileView key={file.path} file={file} download={download} onDownload={startDownload} />
            : folder.phase === 'loading' && folder.path === null && !folder.previous ? <EditorLoading text="Loading your home folder…" />
            : <EditorEmpty text={folder.phase === 'failed' ? '' : 'Choose a file to see it here.'} />}
        </div>
      </div>
      {/* Here, not beside the file: a download goes on while the page shows another place. */}
      <DownloadBar download={download} />
      {d.phase === 'confirm' ? (
        <DownloadConfirm name={d.name} size={d.size} limit={d.limit} returnTo={opener.current}
          onAll={() => void download.confirm('all')} onStart={() => void download.confirm('start')} onCancel={download.cancel} />
      ) : null}
    </main>
  )
}
