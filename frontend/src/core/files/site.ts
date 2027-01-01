import type { FileEntry } from '../api/files'

/**
 * The static site preview: the URL a site file is served at, and the state
 * of the preview in the pane.
 *
 *   siteUrl('/srv/www', 'style.css')
 *     → /api/files/site/%2Fsrv%2Fwww/style.css
 *   startPreview(root, listing) → the SiteState a press of Preview site gives
 *
 * The root is ONE percent-encoded path segment. That is load-bearing: a
 * document served at `/api/files/site/<root>/about/index.html` resolves
 * `style.css` against `/api/files/site/<root>/about/`, so the site's own
 * relative URLs work; split the root on its slashes and they do not.
 */

export type SiteState =
  | { phase: 'idle' }
  /** The frame is showing `url`. */
  | { phase: 'previewing'; root: string; url: string }
  /** The folder's listing is complete and has no index.html: nothing to show. */
  | { phase: 'no-index'; root: string }

export const IDLE: SiteState = { phase: 'idle' }

/**
 * The URL one file of the site is served at: the root as a single
 * percent-encoded segment, then each relative segment encoded on its own so
 * that `/` inside `rel` still separates the path. An empty `rel` is the site
 * root itself, with the trailing slash a directory URL needs.
 */
export function siteUrl(root: string, rel: string): string {
  const base = `/api/files/site/${encodeURIComponent(root)}`
  const parts = rel.split('/').filter((s) => s !== '')
  return parts.length === 0 ? `${base}/` : `${base}/${parts.map(encodeURIComponent).join('/')}`
}

/**
 * Whether a file name is a page the preview origin serves as HTML: `.html`
 * or `.htm`, any case — the same closed table the gateway types with, which
 * matches the final suffix only and refuses a name that is nothing but the
 * suffix (`.html` is a dotfile, not a page).
 */
export function isSitePage(name: string): boolean {
  const dot = name.lastIndexOf('.')
  if (dot <= 0) return false
  const ext = name.slice(dot + 1).toLowerCase()
  return ext === 'html' || ext === 'htm'
}

/**
 * What pressing Preview site does, from the folder's listing.
 *
 * A folder has a site iff its listing names `index.html` — exact and
 * case-sensitive, as the server would read it. When the listing is
 * TRUNCATED and no such entry was seen, the page cannot tell whether there
 * is one, so it does not claim there is none: it opens the preview at the
 * index.html URL and lets the server answer the page or its message page.
 * (Only a folder of more than 10000 entries can reach that branch.)
 */
export function startPreview(root: string, listing: { entries: readonly FileEntry[]; truncated: boolean }): SiteState {
  const hasIndex = listing.entries.some((e) => e.name === 'index.html')
  if (hasIndex || listing.truncated) {
    return { phase: 'previewing', root, url: siteUrl(root, 'index.html') }
  }
  return { phase: 'no-index', root }
}
