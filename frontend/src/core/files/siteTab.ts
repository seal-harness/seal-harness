import { mintSitePreview } from '../api/files'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import { parent } from './paths'
import { isSitePage } from './site'

/**
 * A page of the shown folder, opened on the preview origin in a tab of its
 * own.
 *
 * The pane's preview is scriptless (A1, A5) — a site that ships a script
 * shows what it shows without it. The preview origin is a second listener on
 * another port: a different origin, where the site's script and internet
 * resources are allowed and where nothing a script does can reach the
 * gateway.
 *
 *   const t = openSiteTab(ports)
 *   t.ask('/srv/www/index.html')  → { phase: 'ready', url: 'https://host:57289/s/<tok>/index.html' }
 *   t.ask('/srv/www/style.css')   → { phase: 'idle' }   (not a page)
 *
 * The mint pins the page's FOLDER server-side and answers a URL carrying
 * only a token, so the URL names one page inside that folder and cannot name
 * anything else. A mint that fails — the preview listener is not running,
 * the explorer is off, an older gateway — is `off`: the control is then not
 * offered at all, never a URL that does not answer.
 */
export type SiteTab =
  | { phase: 'idle' }
  /** A mint is in flight for `path`. */
  | { phase: 'loading'; path: string }
  /** `url` opens `path` on the preview origin, in a tab of its own. */
  | { phase: 'ready'; path: string; url: string }
  /** `path` is a page, but no preview origin can be minted for it now. */
  | { phase: 'off'; path: string }

export type SiteTabs = Store<SiteTab> & {
  /** Ask for the page at `path`; null, or a file that is not a page, is idle. */
  ask(path: string | null): void
}

const nameOf = (path: string) => path.slice(path.lastIndexOf('/') + 1)

export function openSiteTab(ports: Ports): SiteTabs {
  const store = createStore<SiteTab>({ phase: 'idle' })
  // A newer ask supersedes an older mint, so a slow answer cannot win; and a
  // press for the file already asked about mints nothing again.
  let seq = 0
  const ask = (path: string | null) => {
    const cur = store.get()
    if (path !== null && cur.phase !== 'idle' && cur.path === path) return
    const mine = ++seq
    if (path === null) { store.set({ phase: 'idle' }); return }
    const file = nameOf(path)
    if (!isSitePage(file)) { store.set({ phase: 'idle' }); return }
    store.set({ phase: 'loading', path })
    void mintSitePreview(ports, parent(path), file).then((r) => {
      if (mine !== seq) return
      store.set(r.ok ? { phase: 'ready', path, url: r.value.url } : { phase: 'off', path })
    })
  }
  return { get: store.get, subscribe: store.subscribe, ask }
}
