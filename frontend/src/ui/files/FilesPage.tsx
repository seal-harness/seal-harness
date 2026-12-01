import { useEffect, useState } from 'react'
import { openFilesBrowser } from '../../core/files/browser'
import { createChunkedDownload } from '../../core/files/chunked'
import { usePorts, useStore } from '../bind/core'
import { saveBytes } from '../platform/browserPorts'
import { sha256OfBlob } from '../platform/sha256'
import { EditorEmpty, EditorLoading } from '../settings/states'
import { useLayout } from '../shell/layout'
import { DownloadConfirm } from './DownloadConfirm'
import { FileView } from './FileView'
import { FolderColumn } from './FolderColumn'

const ROW = { flexDirection: 'row' } as const

/**
 * The host's files, read-only: a folder's entries beside the file chosen
 * from it. The address is the one source of where the page is; under
 * 800 px the folder and the file are two steps.
 */
export function FilesPage({ path }: { path?: string }) {
  const ports = usePorts()
  const { slim } = useLayout()
  const [browser] = useState(() => openFilesBrowser(ports))
  const [download] = useState(() => createChunkedDownload({ ports, sha256: sha256OfBlob, save: saveBytes }))
  useEffect(() => browser.go(path), [browser, path])
  // Leaving the page stops a download; nothing half-fetched is saved.
  useEffect(() => () => download.cancel(), [download])
  const state = useStore(browser)
  const d = useStore(download)
  const { folder, file } = state
  return (
    <main className="main files" style={slim ? undefined : ROW} aria-label="Files">
      <div className={`steps is-${file ? 'editor' : 'list'}`}>
        <FolderColumn state={state} browser={browser} now={ports.clock.now()} />
        {file ? <FileView key={file.path} file={file} download={download} now={ports.clock.now()} />
          : folder.phase === 'loading' && folder.path === null && !folder.previous ? <EditorLoading text="Loading your home folder…" />
          : <EditorEmpty text={folder.phase === 'failed' ? '' : 'Choose a file to see it here.'} />}
      </div>
      {d.phase === 'confirm' ? (
        <DownloadConfirm name={d.name} size={d.size} limit={d.limit}
          onAll={() => void download.confirm('all')} onStart={() => void download.confirm('start')} onCancel={download.cancel} />
      ) : null}
    </main>
  )
}
