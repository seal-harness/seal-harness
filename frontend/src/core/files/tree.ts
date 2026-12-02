/**
 * The Files page's folder tree, rooted at `/` as the Files tab always was.
 *
 *   const t = openFolderTree(ports)
 *   t.start()                  lists `/` and every open folder below it
 *   t.follow('/srv/app/a.md')  opens the folders above an address, never one closed by hand
 *   t.toggle('/srv')           opens or closes a folder; opening lists it the first time
 *   t.retry('/srv')            lists a folder that failed again
 *   t.refresh()                forgets every listing and lists the open folders again
 *   t.setShowHidden(true)      names starting with "." too, as the folder list shows them
 *
 * Only folders reached through real folders are ever listed: the tree is
 * walked from `/` through the listings, so a link (never a folder here) is
 * not followed, and a hidden folder isn't listed while hidden names aren't
 * shown. Open and closed folders are kept for this tab.
 */

import { listFolder, type FileEntry } from '../api/files'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import { tidy, visibleEntries } from './browser'
import { normalise, parent } from './paths'

export type TreeState = {
  /** Each listed folder's entries, tidied. */
  listings: Readonly<Record<string, FileEntry[]>>
  /** Folders whose listing failed. */
  failed: readonly string[]
  /** Open folders. */
  expanded: readonly string[]
  /** Folders closed by hand: following an address never opens them again. */
  collapsed: readonly string[]
  showHidden: boolean
}

/** A folder in the tree: files and links are never in it. */
export type TreeNode = {
  path: string
  name: string
  expanded: boolean
  /** Listed and known to hold no folders (as shown): there is nothing to open. Until it is listed, it may hold some. */
  leaf: boolean
  selected: boolean
  status: 'idle' | 'loading' | 'failed'
  /** A folder's entries, once open and listed. */
  children?: TreeNode[]
}

export type FolderTree = Store<TreeState> & {
  start(): void
  follow(path: string | undefined): void
  toggle(path: string): void
  retry(path: string): void
  refresh(): void
  setShowHidden(on: boolean): void
}

const TREE_KEY = 'seal.files.tree'

const join = (folder: string, name: string) => (folder === '/' ? `/${name}` : `${folder}/${name}`)

/** A path as kept: absolute and already tidy, nothing that climbs. */
const isTidy = (p: unknown): p is string =>
  typeof p === 'string' && p.startsWith('/') && normalise(p) === p && !p.split('/').includes('..')

function remembered(raw: string | null): { expanded: string[]; collapsed: string[] } {
  let v: unknown
  try { v = raw === null ? null : JSON.parse(raw) } catch { v = null }
  const o = (typeof v === 'object' && v !== null ? v : {}) as { expanded?: unknown; collapsed?: unknown }
  const list = (x: unknown) => (Array.isArray(x) ? [...new Set(x.filter(isTidy))] : [])
  return { expanded: list(o.expanded), collapsed: list(o.collapsed) }
}

/** Every folder above `path`, from `/` down to its parent. */
function above(path: string): string[] {
  const out: string[] = []
  for (let p = parent(path); ; p = parent(p)) {
    out.unshift(p)
    if (p === '/') return out
  }
}

/** The folders of a listing as shown: a link is never one, it isn't followed. */
const folders = (entries: FileEntry[], showHidden: boolean) => visibleEntries(entries, showHidden).filter((e) => e.isDir && !e.isSymlink)

/** The tree's nodes for a state: what is shown, open and marked. */
export function treeNodes(state: TreeState, opts: { showHidden: boolean; selected: string | null }): TreeNode[] {
  const open = new Set(state.expanded)
  const failed = new Set(state.failed)
  const nodes = (folder: string): TreeNode[] =>
    folders(state.listings[folder] ?? [], opts.showHidden).map((e) => {
      const path = join(folder, e.name)
      const listed = state.listings[path]
      const leaf = listed !== undefined && folders(listed, opts.showHidden).length === 0
      const expanded = !leaf && open.has(path)
      const status = failed.has(path) ? 'failed' : expanded && !listed ? 'loading' : 'idle'
      return { path, name: e.name, expanded, leaf, selected: path === opts.selected, status, ...(expanded && listed ? { children: nodes(path) } : {}) }
    })
  return nodes('/')
}

export function openFolderTree(ports: Ports): FolderTree {
  const kept = (() => { try { return remembered(ports.tabStore.get(TREE_KEY)) } catch { return remembered(null) } })()
  const store = createStore<TreeState>({ listings: {}, failed: [], ...kept, showHidden: ports.tabStore.get('seal.files.showHidden') === 'true' })
  const patch = (p: Partial<TreeState>) => store.update((s) => ({ ...s, ...p }))
  const asking = new Set<string>()
  // Moves on with every refresh; answers from before it are dropped.
  let round = 0

  const keep = () => {
    const { expanded, collapsed } = store.get()
    try { ports.tabStore.set(TREE_KEY, JSON.stringify({ expanded, collapsed })) } catch { /* kept for this page only */ }
  }

  const list = (path: string) => {
    if (asking.has(path)) return
    asking.add(path)
    const mine = round
    void listFolder(ports, path).then((r) => {
      if (mine !== round) return
      asking.delete(path)
      const s = store.get()
      if (r.ok) patch({ listings: { ...s.listings, [path]: tidy(path, r.value.entries) }, failed: s.failed.filter((p) => p !== path) })
      else patch({ failed: s.failed.includes(path) ? s.failed : [...s.failed, path] })
      ensure()
    })
  }

  /** Lists every open folder that is shown and not listed yet, walking down from `/`. */
  const ensure = () => {
    const s = store.get()
    const open = new Set(s.expanded)
    const failed = new Set(s.failed)
    const walk = (folder: string) => {
      const entries = s.listings[folder]
      if (!entries) {
        if (!failed.has(folder)) list(folder)
        return
      }
      for (const e of visibleEntries(entries, s.showHidden)) {
        const path = join(folder, e.name)
        if (e.isDir && !e.isSymlink && open.has(path)) walk(path)
      }
    }
    walk('/')
  }

  return {
    get: store.get,
    subscribe: store.subscribe,
    start: ensure,
    follow(path) {
      if (path === undefined) return
      const target = normalise(path)
      if (target === '/' || !isTidy(target)) return
      const s = store.get()
      const closed = new Set(s.collapsed)
      const add = above(target).filter((p) => p !== '/' && !closed.has(p) && !s.expanded.includes(p))
      if (add.length === 0) return
      patch({ expanded: [...s.expanded, ...add] })
      keep()
      ensure()
    },
    toggle(path) {
      const s = store.get()
      const opening = !s.expanded.includes(path)
      patch({
        expanded: opening ? [...s.expanded, path] : s.expanded.filter((p) => p !== path),
        collapsed: opening ? s.collapsed.filter((p) => p !== path) : [...s.collapsed.filter((p) => p !== path), path],
      })
      keep()
      if (opening) ensure()
    },
    retry(path) {
      patch({ failed: store.get().failed.filter((p) => p !== path) })
      ensure()
    },
    refresh() {
      round++
      asking.clear()
      patch({ listings: {}, failed: [] })
      ensure()
    },
    setShowHidden(on) {
      if (store.get().showHidden === on) return
      patch({ showHidden: on })
      ensure()
    },
  }
}
