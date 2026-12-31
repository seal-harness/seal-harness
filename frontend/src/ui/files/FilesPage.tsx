import { useEffect, useRef, useState } from 'react'
import { openFilesBrowser } from '../../core/files/browser'
import { createChunkedDownload } from '../../core/files/chunked'
import { normalise } from '../../core/files/paths'
import { IDLE, startPreview, type SiteState } from '../../core/files/site'
import { openSiteTab } from '../../core/files/siteTab'
import { openFolderTree } from '../../core/files/tree'
import { usePorts, useStore } from '../bind/core'
import { useFeature } from '../bind/live'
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
import { SitePreview, SitePreviewNoIndex } from './SitePreview'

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
  const [site, setSite] = useState<SiteState>(IDLE)
  const [siteTab] = useState(() => openSiteTab(ports))
  const siteFeature = useFeature('site-preview')
  const siteTabState = useStore(siteTab)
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
  // The button that opened the site preview, taken before the pane swaps, so
  // Done can hand the focus back to it — after the swap, since in a narrow
  // window the button is display:none while the preview is the shown step and
  // cannot take the focus until the list is the step again.
  const previewOpener = useRef<HTMLElement | null>(null)
  const refocusAfter = useRef(false)
  const openPreview = () => {
    if (folder.phase !== 'ready') return
    previewOpener.current = document.activeElement instanceof HTMLElement && document.activeElement !== document.body ? document.activeElement : null
    setSite(startPreview(folder.path, folder))
  }
  const closePreview = () => {
    refocusAfter.current = true
    setSite(IDLE)
  }
  // A folder change closes the preview: its root is not the folder being
  // shown. This is React's own "adjust state when a prop changes" pattern,
  // done at render rather than in an effect: an effect would draw the old
  // site under the new folder's header for one frame, and comparing the
  // stored root alone is not enough — navigating away and BACK to the same
  // folder would reopen it without a press.
  const [shownFolder, setShownFolder] = useState(folder.path)
  if (shownFolder !== folder.path) {
    setShownFolder(folder.path)
    setSite(IDLE)
  }
  // The shown file's page on the preview origin: asked for when the file
  // changes, so the link in the file's header is a real address by the time
  // anyone can press it (an <a href> a browser can open with no popup
  // blocker and no script). A file that is not a page, or a gateway that
  // does not offer the preview, asks for nothing.
  const pagePath = file && file.phase !== 'link' ? file.path : null
  useEffect(() => { siteTab.ask(siteFeature ? pagePath : null) }, [siteTab, siteFeature, pagePath])
  const siteUrl = file && siteTabState.phase === 'ready' && siteTabState.path === file.path ? siteTabState.url : undefined
  // The Preview site control is offered when the server offers the preview,
  // the listing loaded, and it did not fail (the explorer's own gate lands
  // there — 'file explorer disabled').
  const canPreview = siteFeature && folder.phase === 'ready'
  const previewing = site.phase !== 'idle'
  // Done swaps the pane back first, then puts the focus on the control that
  // opened the preview.
  useEffect(() => {
    if (previewing || !refocusAfter.current) return
    refocusAfter.current = false
    previewOpener.current?.focus()
  }, [previewing])
  const step = slim && treeOpen ? 'tree' : file || previewing ? 'editor' : 'list'
  return (
    <main className="main files" aria-label="Files">
      <div className="files-body">
        <div className={`steps is-${step}`}>
          <FolderTree tree={tree} showHidden={state.showHidden} selected={selected} visible={!slim || step === 'tree'}
            onOpen={(p) => { setTreeOpen(false); if (p !== path) navigate({ page: 'files', path: p }) }}
            onClose={slim ? () => setTreeOpen(false) : undefined} />
          <FolderColumn state={state} browser={browser} onRefresh={refresh} onShowTree={slim ? () => setTreeOpen(true) : undefined}
            onDownload={startDownload} downloading={d.phase === 'preparing' || d.phase === 'running'}
            onPreview={canPreview ? openPreview : undefined} />
          {site.phase === 'previewing'
            ? <SitePreview root={site.root} url={site.url} warning={folder.phase === 'ready' ? folder.warning : null} onDone={closePreview} />
            : site.phase === 'no-index'
            ? <SitePreviewNoIndex root={site.root} onDone={closePreview} />
            : file ? <FileView key={file.path} file={file} download={download} onDownload={startDownload} siteUrl={siteUrl} />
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
