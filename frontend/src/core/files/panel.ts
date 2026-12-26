/**
 * The session's files panel: its working directory, one open folder and
 * one shown file. Read-only.
 *
 *   const p = openFilesPanel(ports, sessionId)
 *   p.get()                 root, folder, file, stale
 *   p.openFolder(path)      a crumb or folder; ignored unless inside the session folder
 *   p.openFile(name)        an entry of the open folder
 *   p.refresh()             loads the folder (and the shown file) again
 *   const stop = p.watch(live)  marks it out of date when the agent runs a step
 *
 * Every path asked for is checked against the session folder first, and a
 * link is never followed, so the panel never shows anything outside it.
 * Files change when the agent runs commands; the panel can't watch them, so
 * a step run by the agent marks what it shows as maybe out of date.
 */

import { getWorkdir, listFolder, readFileText, type FileEntry, type FileText } from '../api/files'
import type { ApiError, Result } from '../api/client'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { Frame } from '../wire/stream'
import { childPath, inside, normalise } from './paths'
import { problemOf } from './problem'

export type RootState = { phase: 'loading' } | { phase: 'failed'; message: string } | { phase: 'ready'; path: string }

export type FolderState =
  | { phase: 'loading'; path: string }
  | { phase: 'ready'; path: string; entries: FileEntry[]; truncated: boolean; warning: string | null; asOf: number }
  /** The folder isn't there (yet): a new session's working copy appears with its first command. */
  | { phase: 'missing'; path: string }
  | { phase: 'failed'; path: string; message: string }

export type FileState =
  | { phase: 'loading'; path: string; name: string }
  | { phase: 'ready'; path: string; name: string; text: FileText; size: number | null }
  | { phase: 'failed'; path: string; name: string; message: string }

export type PanelState = { root: RootState; folder: FolderState | null; file: FileState | null; stale: boolean }

export type FilesPanel = Store<PanelState> & {
  openFolder(path: string): void
  openFile(name: string): void
  refresh(): void
  watch(live: { onFrame(fn: (f: Frame) => void): () => void }): () => void
}

/** Worded as on the Files page; the gateway's own text can name hosts, keys and paths. */
const message = (e: ApiError) => problemOf(e).text

/** Folders first, then by name. Entries whose names would lead out of the folder are dropped. */
function tidy(root: string, folder: string, entries: FileEntry[]): FileEntry[] {
  return entries
    .filter((e) => childPath(root, folder, e.name) !== null)
    .sort((a, b) => Number(b.isDir) - Number(a.isDir) || a.name.localeCompare(b.name))
}

export function openFilesPanel(
  ports: Ports,
  sessionId: string,
): FilesPanel {
  const store = createStore<PanelState>({ root: { phase: 'loading' }, folder: null, file: null, stale: false })
  const patch = (p: Partial<PanelState>) => store.update((s) => ({ ...s, ...p }))
  let folderSeq = 0
  let fileSeq = 0
  const rootPath = () => { const r = store.get().root; return r.phase === 'ready' ? r.path : null }

  const openFolder = (path: string) => {
    const root = rootPath()
    if (root === null || !inside(root, path)) return
    const target = normalise(path)
    const mine = ++folderSeq
    fileSeq++
    patch({ folder: { phase: 'loading', path: target }, file: null })
    void listFolder(ports, target).then((r) => {
      if (mine !== folderSeq) return
      const folder: FolderState = r.ok
        ? { phase: 'ready', path: target, entries: tidy(root, target, r.value.entries), truncated: r.value.truncated, warning: r.value.warning, asOf: ports.clock.now() }
        : r.error.status === 404 ? { phase: 'missing', path: target }
        : { phase: 'failed', path: target, message: message(r.error) }
      patch(r.ok ? { folder, stale: false } : { folder })
    })
  }

  const loadFile = (path: string, name: string, size: number | null) => {
    const mine = ++fileSeq
    patch({ file: { phase: 'loading', path, name } })
    void readFileText(ports, path).then((r: Result<FileText>) => {
      if (mine !== fileSeq) return
      patch({ file: r.ok ? { phase: 'ready', path, name, text: r.value, size } : { phase: 'failed', path, name, message: message(r.error) } })
    })
  }

  const openFile = (name: string) => {
    const root = rootPath()
    const folder = store.get().folder
    if (root === null || folder?.phase !== 'ready') return
    const e = folder.entries.find((x) => x.name === name)
    // A link could point anywhere, so it is never followed.
    if (!e || e.isDir || e.isSymlink) return
    const path = childPath(root, folder.path, name)
    if (path !== null) loadFile(path, name, e.size)
  }

  const loadRoot = () => {
    patch({ root: { phase: 'loading' } })
    void getWorkdir(ports, sessionId).then((r) => {
      if (!r.ok || !r.value.startsWith('/')) {
        patch({ root: { phase: 'failed', message: r.ok ? "Seal didn't name a usable folder for this session." : message(r.error) } })
        return
      }
      const path = normalise(r.value)
      patch({ root: { phase: 'ready', path } })
      openFolder(path)
    })
  }

  const refresh = () => {
    const { root, folder, file } = store.get()
    if (root.phase !== 'ready') return loadRoot()
    const shown = file
    openFolder(folder?.path ?? root.path)
    if (shown) loadFile(shown.path, shown.name, shown.phase === 'ready' ? shown.size : null)
  }

  loadRoot()
  return {
    get: store.get,
    subscribe: store.subscribe,
    openFolder,
    openFile,
    refresh,
    watch: (live) => live.onFrame((f) => {
      if (f.type === 'activity' && f.sessionId === sessionId && f.activity.kind === 'tool-call' && !store.get().stale) patch({ stale: true })
    }),
  }
}
