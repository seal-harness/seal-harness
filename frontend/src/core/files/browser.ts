/**
 * The Files page: the host's folders from `/` down, one open folder and at
 * most one shown file. Read-only. The page's address says where it is, and
 * the page hands each address to `go`.
 *
 *   const b = openFilesBrowser(ports)
 *   b.go(undefined)          the home folder
 *   b.go('/srv/app')         a folder, or a file shown beside its folder
 *   b.refresh()              reads the folder (and the shown file) again
 *   b.setShowHidden(true)    names starting with "." too; kept for the tab
 *
 * Unlike the session's panel nothing confines the paths: the gateway
 * decides what may be read. A link listed in a folder is never followed
 * from the page, and a file reached through a link isn't shown. A folder
 * link typed into the address is listed, though: the gateway reads it as
 * the folder it points to, as it always has.
 */

import { listFolder, readFileText, type FileEntry, type FileText } from '../api/files'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import { childPath, normalise, parent } from './paths'
import { previewKind, type PreviewKind } from './preview'
import { problemOf, type Problem } from './problem'

type ReadyFolder = { phase: 'ready'; path: string; entries: FileEntry[]; truncated: boolean; warning: string | null; asOf: number }

export type FolderView =
  /** `path` is null for the home folder, whose path isn't known yet; `previous` is the folder shown before, kept until this one arrives. */
  | { phase: 'loading'; path: string | null; previous: ReadyFolder | null }
  | ReadyFolder
  | { phase: 'failed'; path: string | null; problem: Problem }

export type FileView =
  | { phase: 'loading'; path: string; name: string; kind: PreviewKind; entry: FileEntry | null }
  /** `text` is null for an image: the page draws it from the gateway. */
  | { phase: 'ready'; path: string; name: string; kind: PreviewKind; entry: FileEntry | null; text: FileText | null }
  /** A link: never followed, so never shown. */
  | { phase: 'link'; path: string; name: string }
  | { phase: 'failed'; path: string; name: string; kind: PreviewKind; entry: FileEntry | null; problem: Problem }

export type BrowserState = { folder: FolderView; file: FileView | null; showHidden: boolean }

export type FilesBrowser = Store<BrowserState> & {
  go(path: string | undefined): void
  refresh(): void
  setShowHidden(on: boolean): void
}

const HIDDEN_KEY = 'seal.files.showHidden'

/** Folders first, then by name; names that would lead out of the folder are dropped. */
export function tidy(folder: string, entries: FileEntry[]): FileEntry[] {
  return entries
    .filter((e) => childPath('/', folder, e.name) !== null)
    .sort((a, b) => Number(b.isDir) - Number(a.isDir) || a.name.localeCompare(b.name))
}

/** The entries to list: without `showHidden`, none whose name starts with ".". */
export const visibleEntries = (entries: FileEntry[], showHidden: boolean): FileEntry[] =>
  showHidden ? entries : entries.filter((e) => !e.name.startsWith('.'))

const nameOf = (path: string) => path.slice(path.lastIndexOf('/') + 1)

export function openFilesBrowser(ports: Ports): FilesBrowser {
  const store = createStore<BrowserState>({
    folder: { phase: 'loading', path: null, previous: null },
    file: null,
    showHidden: ports.tabStore.get(HIDDEN_KEY) === 'true',
  })
  const patch = (p: Partial<BrowserState>) => store.update((s) => ({ ...s, ...p }))
  // Every new place moves this on; an answer for an older one is dropped.
  let seq = 0
  let fileSeq = 0
  let asked: string | undefined

  const readyFolder = (path: string, r: { entries: FileEntry[]; truncated: boolean; warning: string | null }): ReadyFolder =>
    ({ phase: 'ready', path, entries: tidy(path, r.entries), truncated: r.truncated, warning: r.warning, asOf: ports.clock.now() })

  const showFile = (folder: ReadyFolder, path: string) => {
    const name = nameOf(path)
    const entry = folder.entries.find((e) => e.name === name) ?? null
    if (entry?.isSymlink) return patch({ file: { phase: 'link', path, name } })
    const kind = previewKind(name)
    const mine = ++fileSeq
    if (kind === 'image') return patch({ file: { phase: 'ready', path, name, kind, entry, text: null } })
    patch({ file: { phase: 'loading', path, name, kind, entry } })
    void readFileText(ports, path).then((r) => {
      if (mine !== fileSeq) return
      patch({ file: r.ok ? { phase: 'ready', path, name, kind, entry, text: r.value } : { phase: 'failed', path, name, kind, entry, problem: problemOf(r.error) } })
    })
  }

  const begin = (path: string | null) => {
    const mine = ++seq
    fileSeq++
    const shown = store.get().folder
    const previous = shown.phase === 'ready' ? shown : shown.phase === 'loading' ? shown.previous : null
    patch({ folder: { phase: 'loading', path, previous }, file: null })
    return mine
  }

  /** The folder `up`, then the file `path` in it. */
  const loadWithFile = (up: string, path: string, mine = begin(up)) => {
    void listFolder(ports, up).then((u) => {
      if (mine !== seq) return
      if (!u.ok) return patch({ folder: { phase: 'failed', path: up, problem: problemOf(u.error) } })
      const folder = readyFolder(up, u.value)
      patch({ folder })
      showFile(folder, path)
    })
  }

  const load = (target: string | undefined) => {
    const mine = begin(target ?? null)
    void listFolder(ports, target).then((r) => {
      if (mine !== seq) return
      if (r.ok) return patch({ folder: readyFolder(normalise(r.value.path), r.value) })
      // Not a folder: the folder holding it, with the file beside it.
      if (target !== undefined && target !== '/' && r.error.status === 400) return loadWithFile(parent(target), target, mine)
      patch({ folder: { phase: 'failed', path: target ?? null, problem: problemOf(r.error) } })
    })
  }

  const go = (path: string | undefined) => {
    const target = path === undefined ? undefined : normalise(path)
    asked = target
    const { folder } = store.get()
    if (target !== undefined && folder.phase === 'ready') {
      if (target === folder.path) {
        fileSeq++
        return patch({ file: null })
      }
      const entry = parent(target) === folder.path ? folder.entries.find((e) => e.name === nameOf(target)) : undefined
      if (entry && !entry.isDir) return showFile(folder, target)
    }
    load(target)
  }

  return {
    get: store.get,
    subscribe: store.subscribe,
    go,
    refresh() {
      const { folder, file } = store.get()
      if (file && folder.phase === 'ready') loadWithFile(folder.path, file.path)
      else load(asked)
    },
    setShowHidden(on) {
      try { ports.tabStore.set(HIDDEN_KEY, String(on)) } catch { /* kept for this page only */ }
      patch({ showHidden: on })
    },
  }
}
