/**
 * A link whose target is a bare host path — `[notes.md](/Users/you/notes.md)`
 * — becomes the Files page's address for that path.
 *
 * A model asked to link a file sometimes writes the path itself instead of the
 * app's address for it, and the Start page is what a reader gets. The rewrite
 * happens when a reply is drawn, so a reply that got it wrong still opens.
 *
 * Only the links the app has no place for are rewritten: a same-origin,
 * root-relative path that is not an in-app route (those all show the Start
 * page today). Links to another host are left alone however a browser would
 * read them, `//host/a` and `/\host/a` alike; a path with a query or a
 * fragment is left alone because the Files page has no meaning for either;
 * so is one whose segments are not plain names once decoded. The address it
 * makes is the Files page's own — read-only, and the gateway still decides
 * what may be read; never a download route.
 */

import { format, parse } from '../routes'

/**
 * The words the app's own addresses start with. A link starting so is the
 * app's place, or the gateway's own path — never a file on the host.
 */
const APP_WORDS = new Set([
  'sessions', 'session', 'automation', 'settings', 'status', 'machines',
  'harness', 'tab', 'files', 'api',
])

/**
 * The decoded name of a path segment, or null when it is not one plain name:
 * a climb (`.` or `..`, spelled plainly or percent-encoded), a name that
 * hides a slash or a NUL, or one that does not decode at all.
 */
function decodeSegment(segment: string): string | null {
  let name: string
  try {
    name = decodeURIComponent(segment)
  } catch {
    return null
  }
  if (name === '' || name === '.' || name === '..') return null
  if (name.includes('/') || name.includes('\\') || name.includes('\0')) return null
  return name
}

/**
 * The Files page's address for a bare host path, or null when `href` is not
 * one (or is a place in the app already). A root-relative link the app has
 * no place for leads to the Files page as the path it names, even when
 * nothing is there; that still beats the Start page it led to before.
 */
export function filesPageHref(href: string): string | null {
  if (!href.startsWith('/') || href.startsWith('//')) return null
  if (href.includes('\\') || href.includes('?') || href.includes('#')) return null
  // An in-app route (or its older name, `/agents`, `/cron`, …) is already a place.
  if (parse(href).page !== 'start') return null
  const names: string[] = []
  for (const segment of href.split('/')) {
    if (segment === '' || segment === '.') continue
    const name = decodeSegment(segment)
    if (name === null) return null
    names.push(name)
  }
  if (names.length === 0 || APP_WORDS.has(names[0]!.toLowerCase())) return null
  return format({ page: 'files', path: `/${names.join('/')}` })
}
