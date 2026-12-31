/**
 * Bare host paths in a reply open on the Files page.
 *
 * A model asked to link a file sometimes writes the path itself as the link
 * target — `[notes.md](/Users/you/work/notes.md)` — instead of the app's
 * address for it, and the browser lands on the Start page. Those links are
 * rewritten here; every other link is left as it was.
 */

import { describe, expect, it } from 'vitest'
import { parse } from '../routes'
import { filesPageHref } from './fileLink'
import { sanitizeHref } from './parse'

describe('filesPageHref', () => {
  it('turns a bare absolute host path into its Files page address', () => {
    expect(filesPageHref('/Users/you/work/report.md')).toBe('/files?path=%2FUsers%2Fyou%2Fwork%2Freport.md')
    expect(filesPageHref('/srv/app/notes.txt')).toBe('/files?path=%2Fsrv%2Fapp%2Fnotes.txt')
  })

  it('tidies the path before making the address', () => {
    expect(filesPageHref('/Users/you//work/./report.md')).toBe('/files?path=%2FUsers%2Fyou%2Fwork%2Freport.md')
    expect(filesPageHref('/Users/you/docs/')).toBe('/files?path=%2FUsers%2Fyou%2Fdocs')
  })

  it('decodes a percent-encoded name and re-encodes it for the Files page', () => {
    expect(filesPageHref('/Users/you/my%20docs/a%20b.md')).toBe('/files?path=%2FUsers%2Fyou%2Fmy+docs%2Fa+b.md')
  })

  it('leaves the places in the app alone', () => {
    for (const href of ['/', '/sessions/1', '/settings/agents', '/files?path=/a', '/health', '/automation', '/machines', '/sessions/harness/0']) {
      expect(filesPageHref(href), href).toBeNull()
    }
  })

  it('leaves an older app word alone too, so an old bookmark keeps its redirect', () => {
    for (const href of ['/agents', '/repos', '/cron', '/channels/telegram']) expect(filesPageHref(href), href).toBeNull()
  })

  it('leaves links to other hosts alone, however a browser would read them', () => {
    for (const href of ['https://example.com/Users/you/a.md', '//example.com/a', '/\\example.com/a', '/a\\b.md', 'mailto:a@b.c']) {
      expect(filesPageHref(href), href).toBeNull()
    }
  })

  it('leaves a relative path alone: it has no host root to resolve from', () => {
    for (const href of ['report.md', './report.md', 'docs/report.md', '../report.md', '']) {
      expect(filesPageHref(href), href).toBeNull()
    }
  })

  it('leaves a path with a query or a fragment alone: the Files page has no meaning for either', () => {
    expect(filesPageHref('/Users/you/report.md?x=1')).toBeNull()
    expect(filesPageHref('/Users/you/report.md#L10')).toBeNull()
  })

  it('is not a way to reach the gateway API: no /api/ path is rewritten', () => {
    expect(filesPageHref('/api/files/download?path=/etc/passwd')).toBeNull()
    expect(filesPageHref('/api/files/content?path=/etc/passwd')).toBeNull()
    expect(filesPageHref('/api/sessions')).toBeNull()
    expect(filesPageHref('/API/files/content')).toBeNull()
    expect(filesPageHref('/%61pi/files/content')).toBeNull()
  })

  it('refuses a path that would climb out of its folder, spelled any way', () => {
    for (const href of ['/a/../etc', '/a/%2e%2e/etc', '/a/%2E%2E/etc', '/a/./b/..', '/a/%2Fb', '/a/%00b', '/%E0%A4%A']) {
      expect(filesPageHref(href), href).toBeNull()
    }
  })

  it('makes an address the app reads as that file on the Files page, and a link still allowed', () => {
    const href = filesPageHref('/Users/you/work/notes.md')!
    expect(parse(href)).toEqual({ page: 'files', path: '/Users/you/work/notes.md' })
    expect(sanitizeHref(href)).toBe(href)
  })
})
