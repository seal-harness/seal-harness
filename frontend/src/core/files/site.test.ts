import { IDLE, siteUrl, startPreview } from './site'

const listing = (names: string[], truncated = false) => ({
  entries: names.map((name) => ({ name, isDir: false, isSymlink: false, size: 1, mtime: null })),
  truncated,
})

describe('siteUrl', () => {
  it('the root is ONE percent-encoded segment, never split on "/"', () => {
    // A split root breaks base-URL resolution for every asset: style.css
    // would resolve against /api/files/site/ instead of the site's root.
    expect(siteUrl('/srv/www', 'style.css')).toContain('%2Fsrv%2Fwww/')
    expect(siteUrl('/srv/www', 'style.css')).not.toContain('/srv/www')
  })

  it('builds the opening URL for index.html', () => {
    expect(siteUrl('/srv/www', 'index.html')).toBe('/api/files/site/%2Fsrv%2Fwww/index.html')
  })

  it('encodes each relative segment on its own', () => {
    expect(siteUrl('/srv/www', 'about/index.html')).toBe('/api/files/site/%2Fsrv%2Fwww/about/index.html')
    expect(siteUrl('/srv/www', 'a b/c#d.html')).toBe('/api/files/site/%2Fsrv%2Fwww/a%20b/c%23d.html')
  })

  it('treats a root with a trailing slash and spaces the same way', () => {
    expect(siteUrl('/Users/me/my site', 'index.html'))
      .toBe('/api/files/site/%2FUsers%2Fme%2Fmy%20site/index.html')
  })

  it('an empty rel is the bare root plus a slash (never a bare-root document)', () => {
    expect(siteUrl('/srv/www', '')).toBe('/api/files/site/%2Fsrv%2Fwww/')
  })
})

describe('startPreview — the no-index rule', () => {
  it('a folder with index.html opens the preview at index.html', () => {
    const s = startPreview('/srv/www', listing(['index.html', 'style.css']))
    expect(s.phase).toBe('previewing')
    if (s.phase === 'previewing') {
      expect(s.root).toBe('/srv/www')
      expect(s.url).toBe('/api/files/site/%2Fsrv%2Fwww/index.html')
    }
  })

  it('index.html must be exact and case-sensitive: INDEX.HTML is not it', () => {
    const s = startPreview('/srv/www', listing(['INDEX.HTML', 'style.css']))
    expect(s.phase).toBe('no-index')
  })

  it('a complete listing without index.html is no-index, and names the folder', () => {
    const s = startPreview('/srv/www', listing(['style.css']))
    expect(s.phase).toBe('no-index')
    if (s.phase === 'no-index') expect(s.root).toBe('/srv/www')
  })

  it('a TRUNCATED listing with no index.html seen lets the server answer', () => {
    // A >10000-entry folder cannot be trusted to say there is no index.html.
    const s = startPreview('/srv/www', listing(['a.css'], true))
    expect(s.phase).toBe('previewing')
    if (s.phase === 'previewing') {
      expect(s.url).toBe('/api/files/site/%2Fsrv%2Fwww/index.html')
    }
  })

  it('a truncated listing that DOES show index.html still previews', () => {
    const s = startPreview('/srv/www', listing(['index.html'], true))
    expect(s.phase).toBe('previewing')
  })
})

describe('IDLE', () => {
  it('is a plain idle state with no root and no url', () => {
    expect(IDLE).toEqual({ phase: 'idle' })
  })
})
