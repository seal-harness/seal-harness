import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { render, screen, fireEvent, cleanup, waitFor } from '@testing-library/react'
import { FilesView } from '../FilesView'
import type { FileListing, FileContent } from '../../types'

const origClipboard = navigator.clipboard
const origExecCommand = document.execCommand

// ── Fetch-layer stubs ────────────────────────────────────────────────────
//
// These tests stub `global.fetch` (the suite's established idiom) and drive
// the REAL hooks, so the two-call budget and cache reuse are observable.
// Mocking `fetchFileListing` from useApi would not work: the hooks call it as
// a module-internal binding (useApi.ts:1767, :1802), so replacing the export
// would silently intercept nothing.

function makeListing(overrides: Partial<FileListing> = {}): FileListing {
  return {
    path: '/home/user',
    entries: [
      { name: 'documents', isDir: true, isSymlink: false, size: null, mtime: '2026-01-01T00:00:00Z' },
      { name: 'photos', isDir: true, isSymlink: false, size: null, mtime: '2026-01-02T00:00:00Z' },
      { name: 'readme.txt', isDir: false, isSymlink: false, size: 1024, mtime: '2026-01-03T00:00:00Z' },
      { name: 'script.sh', isDir: false, isSymlink: false, size: 512, mtime: '2026-01-04T00:00:00Z' },
    ],
    truncated: false,
    warning: null,
    ...overrides,
  }
}

function makeContent(overrides: Partial<FileContent> = {}): FileContent {
  return {
    path: '/home/user/readme.txt',
    content: '# README\n\nHello, world!\n',
    truncated: false,
    linesRead: 3,
    isBinary: false,
    ...overrides,
  }
}

type Route = { status?: number; body?: unknown; truncated?: boolean; size?: number }

/** Map of path -> response. A path absent from the map yields 404. */
let routes: Map<string, Route>
let fetchMock: ReturnType<typeof vi.fn>

function jsonRes(status: number, body: unknown) {
  return {
    ok: status >= 200 && status < 300,
    status,
    json: async () => body,
    headers: new Headers(),
    blob: async () => new Blob([]),
  } as unknown as Response
}

/** Always register '/', since the rail seed always asks for it. */
function ensureRoot() {
  if (!routes.has('/')) routes.set('/', { body: makeListing({ path: '/', entries: [] }) })
}

function setupFetch() {
  fetchMock = vi.fn(async (input: RequestInfo | URL) => {
    const url = String(input)
    const m = url.match(/[?&]path=([^&]*)/)
    const path = m ? decodeURIComponent(m[1]!) : null
    const isContent = url.includes('/api/files/content')
    const isDownload = url.includes('/api/files/download')

    const isStat = url.includes('/api/files/stat')
    const isManifest = url.includes('/api/files/download/manifest')
    const isChunk = url.includes('/api/files/download/chunk')

    ensureRoot()
    if (isStat) {
      const r = routes.get(path ?? '') ?? {}
      const size = (r as { size?: number }).size ?? 131072
      return jsonRes(200, { path: path ?? '', size, mtimeEpoch: 1700000000 })
    }
    if (isManifest) {
      const r = routes.get(path ?? '') ?? {}
      const size = (r as { size?: number }).size ?? 131072
      return jsonRes(200, { path: path ?? '', size, mtimeEpoch: 1700000000, chunkSize: 4194304, chunkCount: Math.max(1, Math.ceil(size / 4194304)) })
    }
    if (isChunk) {
      return {
        ok: true, status: 200,
        headers: new Headers({ 'X-Chunk-SHA256': 'fake-sha', 'X-Chunk-Index': '0' }),
        arrayBuffer: async () => new ArrayBuffer(0),
        json: async () => ({}),
        blob: async () => new Blob([]),
      } as unknown as Response
    }
    if (isDownload) {
      const r = routes.get(path ?? '') ?? {}
      return {
        ok: true,
        status: 200,
        headers: new Headers(r.truncated ? { 'X-Truncated': 'true' } : {}),
        blob: async () => new Blob(['x']),
        json: async () => ({}),
      } as unknown as Response
    }

    // A `null` path means "resolve $HOME" (no path param at all).
    const route = path === null ? routes.get('') : routes.get(path)
    if (!route) return jsonRes(404, { error: 'not found' })
    const primary = route.body ?? (isContent ? makeContent() : makeListing())
    // Batched rail listings: answer every `paths` value from the same route
    // table, mirroring the backend (which returns only complete listings).
    const extraPaths = [...url.matchAll(/[?&]paths=([^&]*)/g)].map((mm) =>
      decodeURIComponent(mm[1]!),
    )
    if (extraPaths.length > 0) {
      const rail = extraPaths
        .map((p) => routes.get(p)?.body as FileListing | undefined)
        .filter((l): l is FileListing => l !== undefined)
      return jsonRes(route.status ?? 200, { ...(primary as object), rail })
    }
    return jsonRes(route.status ?? 200, primary)
  })
  vi.stubGlobal('fetch', fetchMock)
}

/** The list of `path` query values requested, in order. */
function requestedPaths(): (string | null)[] {
  return fetchMock.mock.calls.map((c) => {
    const url = String(c[0])
    const m = url.match(/[?&]path=([^&]*)/)
    return m ? decodeURIComponent(m[1]!) : null
  })
}


/** Register a parent listing that contains `name` as a directory, so the
 *  two-call probe can resolve the target's kind. */
function registerParent(targetPath: string, name: string, isDir = true) {
  const parent = targetPath.slice(0, targetPath.lastIndexOf('/')) || '/'
  routes.set(parent, {
    body: makeListing({ path: parent, entries: [
      { name, isDir, isSymlink: false, size: isDir ? null : 10, mtime: null },
    ] }),
  })
  return parent
}


/** Register `/` plus every ancestor down to `target` (inclusive of the
 *  parent listing) so the root-seeded rail can expand to reach it.
 *  `leafs` maps a directory path to the names it contains. */
function registerChain(target: string, leafs: Record<string, string[]> = {}) {
  routes.set('/', { body: makeListing({ path: '/', entries: [] }) })
  const parts = target.split('/').filter(Boolean)
  let acc = ''
  for (let i = 0; i < parts.length; i++) {
    const parent = acc || '/'
    const name = parts[i]!
    const existing = routes.get(parent)?.body as FileListing | undefined
    const names = leafs[parent] ?? [name]
    routes.set(parent, {
      body: makeListing({
        path: parent,
        entries: names.map((n) => ({
          name: n,
          isDir: true,
          isSymlink: false,
          size: null,
          mtime: null,
        })),
        ...(existing ? {} : {}),
      }),
    })
    acc = parent === '/' ? `/${name}` : `${parent}/${name}`
  }
  return acc
}

function setLocation(path?: string) {
  const search = new URLSearchParams()
  if (path) search.set('path', path)
  const qs = search.toString()
  window.history.replaceState(null, '', qs ? `/files?${qs}` : '/files')
}

beforeEach(() => {
  routes = new Map()
  setLocation()
  // jsdom does not implement createObjectURL; downloadFile calls it
  // (useApi.ts:1830) and its catch would otherwise swallow the throw and
  // silently report {truncated:false}.
  URL.createObjectURL = vi.fn(() => 'blob:x') as unknown as typeof URL.createObjectURL
  URL.revokeObjectURL = vi.fn()
  setupFetch()
})

afterEach(() => {
  cleanup()
  Object.defineProperty(navigator, 'clipboard', {
    value: origClipboard, configurable: true, writable: true,
  })
  document.execCommand = origExecCommand
  window.history.replaceState(null, '', '/')
  vi.unstubAllGlobals()
  vi.restoreAllMocks()
})

// ── Tests ────────────────────────────────────────────────────────────────

describe('FilesView', () => {
  it('renders directory listing with entries', async () => {
    setLocation('/home/user')
    registerParent('/home/user', 'user')
    routes.set('/home/user', { body: makeListing() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('file-entry-readme.txt')).toBeTruthy())
    expect(screen.getByTestId('file-entry-documents')).toBeTruthy()
    expect(screen.getByTestId('file-entry-photos')).toBeTruthy()
    expect(screen.getByTestId('file-entry-script.sh')).toBeTruthy()
  })

  it('sorts entries: directories first, then files (each alphabetical)', async () => {
    setLocation('/home/user')
    routes.set('/home/user', {
      body: makeListing({
        entries: [
          { name: 'zebra.txt', isDir: false, isSymlink: false, size: 1, mtime: null },
          { name: 'alpha', isDir: true, isSymlink: false, size: null, mtime: null },
          { name: 'beta', isDir: true, isSymlink: false, size: null, mtime: null },
          { name: 'apple.txt', isDir: false, isSymlink: false, size: 1, mtime: null },
        ],
      }),
    })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    const { container } = render(<FilesView />)
    await waitFor(() => expect(container.querySelectorAll('[data-testid^="file-entry-"]').length).toBe(4))
    const rows = container.querySelectorAll('[data-testid^="file-entry-"]')
    expect(rows[0]!.getAttribute('data-testid')).toBe('file-entry-alpha')
    expect(rows[1]!.getAttribute('data-testid')).toBe('file-entry-beta')
    expect(rows[2]!.getAttribute('data-testid')).toBe('file-entry-apple.txt')
    expect(rows[3]!.getAttribute('data-testid')).toBe('file-entry-zebra.txt')
  })

  it('renders breadcrumb segments from the current path', async () => {
    setLocation('/home/user')
    routes.set('/home/user', { body: makeListing({ path: '/home/user' }) })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('breadcrumb-/home/user')).toBeTruthy())
    expect(screen.getByTestId('breadcrumb-/')).toBeTruthy()
    expect(screen.getByTestId('breadcrumb-/home')).toBeTruthy()
  })

  it('navigates into a subdirectory on click (updates URL via pushState)', async () => {
    setLocation('/home/user')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home/user/documents', { body: makeListing({ path: '/home/user/documents', entries: [] }) })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('file-entry-documents')).toBeTruthy())
    const pushSpy = vi.spyOn(window.history, 'pushState')
    fireEvent.click(screen.getByTestId('file-entry-documents'))
    expect(pushSpy).toHaveBeenCalled()
    const pushedUrl = pushSpy.mock.calls[0]![2] as string
    expect(pushedUrl).toContain('/files')
    expect(pushedUrl).toContain('path=' + encodeURIComponent('/home/user/documents'))
  })

  it('breadcrumb segment click navigates to that parent directory', async () => {
    setLocation('/home/user')
    routes.set('/home/user', { body: makeListing({ path: '/home/user' }) })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('breadcrumb-/home')).toBeTruthy())
    const pushSpy = vi.spyOn(window.history, 'pushState')
    fireEvent.click(screen.getByTestId('breadcrumb-/home'))
    expect(pushSpy).toHaveBeenCalled()
    expect(pushSpy.mock.calls[0]![2] as string).toContain('path=' + encodeURIComponent('/home'))
  })

  it('file entries expose open and download affordances', async () => {
    setLocation('/home/user')
    registerParent('/home/user', 'user')
    routes.set('/home/user', { body: makeListing() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('file-entry-readme.txt')).toBeTruthy())
    expect(screen.getByTestId('download-readme.txt')).toBeTruthy()
  })

  it('activating a file row opens the viewer (no view= param)', async () => {
    setLocation('/home/user')
    registerParent('/home/user', 'user')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home/user/readme.txt', { body: makeContent() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('file-entry-readme.txt')).toBeTruthy())
    const pushSpy = vi.spyOn(window.history, 'pushState')
    fireEvent.click(screen.getByTestId('file-entry-readme.txt'))
    expect(pushSpy).toHaveBeenCalled()
    const url = pushSpy.mock.calls[0]![2] as string
    expect(url).toContain('path=' + encodeURIComponent('/home/user/readme.txt'))
    expect(url).not.toContain('view=')
  })

  it('viewer escapes file content (XSS)', async () => {
    setLocation('/home/user/readme.txt')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    routes.set('/home/user/readme.txt', {
      body: makeContent({ content: '<script>alert(1)</script>' }),
    })
    const { container } = render(<FilesView />)
    await waitFor(() => expect(container.querySelector('pre')).not.toBeNull())
    const pre = container.querySelector('pre')!
    expect(pre.textContent).toContain('<script>alert(1)</script>')
    expect(pre.querySelector('script')).toBeNull()
  })

  it('binary file shows message, no <pre>', async () => {
    setLocation('/home/user/data.bin')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    routes.set('/home/user/data.bin', { body: makeContent({ isBinary: true, content: '' }) })
    const { container } = render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('binary-file-message')).toBeTruthy())
    expect(container.querySelector('pre')).toBeNull()
  })

  it('viewer exposes download + back', async () => {
    setLocation('/home/user/readme.txt')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    routes.set('/home/user/readme.txt', { body: makeContent() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('content-download')).toBeTruthy())
    expect(screen.getByTestId('content-back')).toBeTruthy()
  })

  // ── Inline image preview ────────────────────────────────────────────────
  //
  // An allowlisted image is rendered by the browser from the inline
  // endpoint, NOT fetched as JSON text. The content route is capped at
  // 128 KiB, so using it would hand back an undecodable fragment.
  describe('image preview', () => {
    /** Register `/`, `/home` and the target's parent so the target resolves
     *  to a FILE entry in its parent listing. */
    function registerImageTarget(target: string) {
      const parent = target.slice(0, target.lastIndexOf('/')) || '/'
      const name = target.slice(target.lastIndexOf('/') + 1)
      routes.set('/', { body: makeListing({ path: '/', entries: [] }) })
      routes.set('/home', {
        body: makeListing({
          path: '/home',
          entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }],
        }),
      })
      routes.set(parent, {
        body: makeListing({
          path: parent,
          entries: [{ name, isDir: false, isSymlink: false, size: 1024, mtime: null }],
        }),
      })
    }

    it('renders an <img> for a .png instead of the binary message', async () => {
      const target = '/home/user/photo.png'
      setLocation(target)
      registerImageTarget(target)
      render(<FilesView />)
      await waitFor(() => expect(screen.getByTestId('media-image')).toBeTruthy())
      expect(screen.queryByTestId('binary-file-message')).toBeNull()
    })

    it('points the <img> at the inline endpoint', async () => {
      const target = '/home/user/photo.png'
      setLocation(target)
      registerImageTarget(target)
      render(<FilesView />)
      await waitFor(() => expect(screen.getByTestId('media-image')).toBeTruthy())
      const img = screen.getByTestId('media-image') as HTMLImageElement
      expect(img.getAttribute('src')).toBe(
        `/api/files/download?path=${encodeURIComponent(target)}&inline=1`,
      )
    })

    it('never fetches the truncating JSON content route for an image', async () => {
      const target = '/home/user/photo.png'
      setLocation(target)
      registerImageTarget(target)
      render(<FilesView />)
      await waitFor(() => expect(screen.getByTestId('media-image')).toBeTruthy())
      const contentCalls = fetchMock.mock.calls.filter((c) =>
        String(c[0]).includes('/api/files/content'),
      )
      expect(contentCalls).toHaveLength(0)
    })

    it('previews every allowlisted extension', async () => {
      for (const ext of ['jpg', 'jpeg', 'gif', 'webp', 'avif', 'bmp', 'ico', 'svg']) {
        const target = `/home/user/pic.${ext}`
        setLocation(target)
        registerImageTarget(target)
        const { unmount } = render(<FilesView />)
        await waitFor(() => expect(screen.getByTestId('media-image')).toBeTruthy())
        unmount()
      }
    })

    it('previews .svg in an <img> (script never runs in that context)', async () => {
      const target = '/home/user/logo.svg'
      setLocation(target)
      registerImageTarget(target)
      render(<FilesView />)
      await waitFor(() => expect(screen.getByTestId('media-image')).toBeTruthy())
      const img = screen.getByTestId('media-image') as HTMLImageElement
      // Still the inline endpoint, which serves the SVG with its hardening CSP.
      expect(img.getAttribute('src')).toBe(
        `/api/files/download?path=${encodeURIComponent(target)}&inline=1`,
      )
      // Crucially an <img>, never inline SVG markup or an <object>/<iframe>:
      // those would run the file's script in this origin.
      expect(document.querySelector('object')).toBeNull()
      expect(document.querySelector('iframe')).toBeNull()
    })

    // The preview must never put SVG *markup* into the page. Inlining it, or
    // using <object>/<embed>/<iframe>, would run the file's script in this
    // origin — only <img> is a safe render context.
    it('never inlines SVG markup into the document (XSS)', async () => {
      const target = '/home/user/evil.svg'
      setLocation(target)
      registerImageTarget(target)
      const { container } = render(<FilesView />)
      await waitFor(() => expect(screen.getByTestId('media-image')).toBeTruthy())

      expect(container.querySelector('object')).toBeNull()
      expect(container.querySelector('embed')).toBeNull()
      expect(container.querySelector('iframe')).toBeNull()
      // The preview element is an IMG: the browser applies its restricted
      // image decode path, so the file gets no document and no script engine.
      expect(screen.getByTestId('media-image').tagName).toBe('IMG')
    })

    it('shows an error state when the image fails to load', async () => {
      const target = '/home/user/broken.png'
      setLocation(target)
      registerImageTarget(target)
      render(<FilesView />)
      // A busy machine can need more than the default second to render.
      await waitFor(() => expect(screen.getByTestId('media-image')).toBeTruthy(), { timeout: 5000 })
      fireEvent.error(screen.getByTestId('media-image'))
      await waitFor(() => expect(screen.getByTestId('media-error')).toBeTruthy(), { timeout: 5000 })
      expect(screen.queryByTestId('media-image')).toBeNull()
    })

    it('exposes download + back affordances', async () => {
      const target = '/home/user/photo.png'
      setLocation(target)
      registerImageTarget(target)
      render(<FilesView />)
      await waitFor(() => expect(screen.getByTestId('media-download')).toBeTruthy())
      expect(screen.getByTestId('media-back')).toBeTruthy()
    })
  })

  it('viewer download uses fetch, not <a href>', async () => {
    setLocation('/home/user/readme.txt')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    routes.set('/home/user/readme.txt', { body: makeContent() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('content-download')).toBeTruthy())
    fetchMock.mockClear()
    fireEvent.click(screen.getByTestId('content-download'))
    await waitFor(() =>
      expect(requestedPaths()).toContain('/home/user/readme.txt'),
    )
    expect(fetchMock.mock.calls.some((c) => String(c[0]).includes('/download'))).toBe(true)
  })

  it('listing download does not navigate', async () => {
    setLocation('/home/user')
    registerParent('/home/user', 'user')
    routes.set('/home/user', { body: makeListing() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('download-readme.txt')).toBeTruthy())
    const pushSpy = vi.spyOn(window.history, 'pushState')
    fireEvent.click(screen.getByTestId('download-readme.txt'))
    await waitFor(() =>
      expect(fetchMock.mock.calls.some((c) => String(c[0]).includes('/download'))).toBe(true),
    )
    expect(pushSpy).not.toHaveBeenCalled()
  })

  it('listing download uses chunked path', async () => {
    setLocation('/home/user')
    registerParent('/home/user', 'user')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home/user/readme.txt', { size: 131072 })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('download-readme.txt')).toBeTruthy())
    fireEvent.click(screen.getByTestId('download-readme.txt'))
    // The chunked download path is used — progress UI or done state appears.
    await waitFor(() => {
      const prog = screen.queryByTestId('download-progress')
      const done = screen.queryByTestId('download-done')
      const err = screen.queryByTestId('download-error')
      expect(prog || done || err).toBeTruthy()
    })
  })

  it('viewer download uses chunked path', async () => {
    setLocation('/home/user/readme.txt')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    routes.set('/home/user/readme.txt', { body: makeContent(), size: 131072 })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('content-download')).toBeTruthy())
    fireEvent.click(screen.getByTestId('content-download'))
    await waitFor(() => {
      const prog = screen.queryByTestId('download-progress')
      const done = screen.queryByTestId('download-done')
      const err = screen.queryByTestId('download-error')
      expect(prog || done || err).toBeTruthy()
    })
  })

  it('sensitive-directory banner (listing)', async () => {
    setLocation('/etc')
    routes.set('/etc', {
      body: makeListing({ path: '/etc', entries: [], warning: 'This directory contains sensitive files' }),
    })
    routes.set('/', { body: makeListing({ path: '/', entries: [{ name: 'etc', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('warning-banner')).toBeTruthy())
    expect(screen.getByText(/sensitive/i)).toBeTruthy()
  })

  it('listing data truncation', async () => {
    setLocation('/home/user')
    routes.set('/home/user', { body: makeListing({ truncated: true }) })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('listing-truncated')).toBeTruthy())
  })

  it('content data truncation', async () => {
    setLocation('/home/user/readme.txt')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    routes.set('/home/user/readme.txt', { body: makeContent({ truncated: true }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('content-truncated')).toBeTruthy())
  })

  it('404 error state', async () => {
    setLocation('/nonexistent')
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('files-error')).toBeTruthy())
    expect(screen.getByText(/not found/i)).toBeTruthy()
  })

  it('403 error state', async () => {
    setLocation('/root')
    routes.set('/root', { status: 403, body: { error: 'forbidden' } })
    routes.set('/', { body: makeListing({ path: '/', entries: [] }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('files-error')).toBeTruthy())
    expect(screen.getByText(/disabled|forbidden/i)).toBeTruthy()
  })

  it('400 error state', async () => {
    setLocation('/bad')
    routes.set('/bad', { status: 400, body: { error: 'bad request' } })
    routes.set('/', { body: makeListing({ path: '/', entries: [{ name: 'bad', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('files-error')).toBeTruthy())
    expect(screen.getByText(/bad request|invalid/i)).toBeTruthy()
  })

  it('loading spinner', () => {
    setLocation('/home/user')
    // No routes registered: the fetch resolves asynchronously, so the initial
    // render is the loading state.
    render(<FilesView />)
    expect(screen.getByTestId('files-loading')).toBeTruthy()
  })

  it('absent path defaults to home; the rail still roots at /', async () => {
    setLocation()
    routes.set('', { body: makeListing({ path: '/home/user' }) })
    routes.set('/', { body: makeListing({ path: '/', entries: [] }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('file-entry-readme.txt')).toBeTruthy())
    // The $HOME request is still made for the main pane…
    expect(requestedPaths()).toContain(null)
    // …and the rail is seeded from the filesystem root, not the parent.
    expect(requestedPaths()).toContain('/')
  })

  it('viewer Back returns to parent (no view= param)', async () => {
    setLocation('/home/user/readme.txt')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    routes.set('/home/user/readme.txt', { body: makeContent() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('content-back')).toBeTruthy())
    const pushSpy = vi.spyOn(window.history, 'pushState')
    fireEvent.click(screen.getByTestId('content-back'))
    expect(pushSpy).toHaveBeenCalled()
    const url = pushSpy.mock.calls[0]![2] as string
    expect(url).toContain('path=' + encodeURIComponent('/home/user'))
    expect(url).not.toContain('view=')
  })


  // ── Rooted tree: navigation must not change the rail ────────────────────

  it('roots the rail at the filesystem root, not at parent(path)', async () => {
    setLocation('/home/user')
    registerChain('/home/user', { '/': ['home', 'etc'], '/home': ['user'] })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('rail-node-/home')).toBeTruthy())
    // Root-level siblings are visible, proving the root is `/`.
    expect(screen.getByTestId('rail-node-/etc')).toBeTruthy()
  })

  it('collapses everything except the current directory chain on first load', async () => {
    setLocation('/home/user')
    registerChain('/home/user', { '/': ['home'], '/home': ['user'] })
    routes.set('/home/user', { body: makeListing({ path: '/home/user', entries: [] }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('rail-node-/home/user')).toBeTruthy())
    // Ancestors of the target are expanded…
    expect(screen.getByTestId('rail-glyph-/home').querySelector('svg')?.style.transform)
      .toBe('rotate(90deg)')
    // …and an unrelated root sibling stays collapsed.
    // ('/etc' was not registered under '/', so assert on the absence of any
    // expanded node other than the chain.)
    expect(screen.queryByTestId('rail-node-/etc')).toBeNull()
  })

  it('does not collapse anything when navigating to a sibling directory', async () => {
    setLocation('/home/user')
    registerChain('/home/user', { '/': ['home'], '/home': ['user', 'other'] })
    routes.set('/home/user', { body: makeListing({ path: '/home/user', entries: [] }) })
    routes.set('/home/other', { body: makeListing({ path: '/home/other', entries: [] }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('rail-node-/home/user')).toBeTruthy())

    const expandedPaths = () =>
      [...screen.getByTestId('file-tree').querySelectorAll('[data-testid^="rail-glyph-"]')]
        .filter((el) => el.querySelector('svg')?.style.transform === 'rotate(90deg)')
        .map((el) => el.getAttribute('data-testid')!.replace('rail-glyph-', ''))
    const before = expandedPaths()

    fireEvent.click(screen.getByTestId('rail-node-/home/other'))
    await waitFor(() => expect(screen.getByTestId('breadcrumb-/home/other')).toBeTruthy())

    // Sticky additions: navigation may add, never remove.
    const after = expandedPaths()
    before.forEach((p) => expect(after).toContain(p))
    expect(after).toContain('/home')
  })

  it('does not re-open a manually collapsed ancestor on navigation', async () => {
    setLocation('/home/user/readme.txt')
    routes.set('/', { body: makeListing({ path: '/', entries: [{ name: 'home', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    routes.set('/home/user', { body: makeListing({ path: '/home/user', entries: [
      { name: 'readme.txt', isDir: false, isSymlink: false, size: 1, mtime: null },
    ] }) })
    routes.set('/home/user/readme.txt', { body: makeContent() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('file-content-pre')).toBeTruthy())

    // Manually collapse /home.
    fireEvent.click(screen.getByTestId('rail-node-/home'))
    await waitFor(() =>
      expect(screen.getByTestId('rail-glyph-/home').querySelector('svg')?.style.transform).toBe('none'),
    )

    // Navigate elsewhere and back onto the same deep path.
    const push = window.history.pushState.bind(window.history)
    push(null, '', '/files?path=' + encodeURIComponent('/home/user'))
    window.dispatchEvent(new PopStateEvent('popstate'))
    await waitFor(() => expect(screen.getByTestId('breadcrumb-/home/user')).toBeTruthy())
    push(null, '', '/files?path=' + encodeURIComponent('/home/user/readme.txt'))
    window.dispatchEvent(new PopStateEvent('popstate'))
    await waitFor(() => expect(screen.getByTestId('file-content-pre')).toBeTruthy())

    // /home stays collapsed: navigation never overrides a manual collapse.
    expect(screen.getByTestId('rail-glyph-/home').querySelector('svg')?.style.transform).toBe('none')
  })

  // ── New behaviour ──────────────────────────────────────────────────────

  it('breadcrumb collapses middle segments for deep paths', async () => {
    setLocation('/a/b/c/d/e/f')
    routes.set('/a/b/c/d/e/f', { body: makeListing({ path: '/a/b/c/d/e/f', entries: [] }) })
    routes.set('/a/b/c/d/e', { body: makeListing({ path: '/a/b/c/d/e', entries: [] }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('breadcrumbs')).toBeTruthy())
    const crumb = screen.getByTestId('breadcrumbs')
    // first + last always present
    expect(crumb.textContent).toContain('a')
    expect(crumb.textContent).toContain('f')
    expect(screen.getByTestId('breadcrumb-ellipsis')).toBeTruthy()
  })

  it('rows are keyboard-operable: Enter and Space activate', async () => {
    setLocation('/home/user')
    registerParent('/home/user', 'user')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home/user/readme.txt', { body: makeContent() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('file-entry-readme.txt')).toBeTruthy())
    const row = screen.getByTestId('file-entry-readme.txt')
    expect(row.tagName).toBe('A')
    expect(row.getAttribute('aria-label')).toBeTruthy()
    const pushSpy = vi.spyOn(window.history, 'pushState')
    fireEvent.click(row)
    expect(pushSpy).toHaveBeenCalled()
  })

  it('rows are focusable', async () => {
    setLocation('/home/user')
    registerParent('/home/user', 'user')
    routes.set('/home/user', { body: makeListing() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('file-entry-readme.txt')).toBeTruthy())
    const row = screen.getByTestId('file-entry-readme.txt')
    row.focus()
    expect(document.activeElement).toBe(row)
  })

  it('empty directory shows a message', async () => {
    setLocation('/home/empty')
    routes.set('/home/empty', { body: makeListing({ path: '/home/empty', entries: [] }) })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'empty', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('empty-directory')).toBeTruthy())
  })

  it('cold-loads a bookmarked file to the correct view', async () => {
    setLocation('/a/b/c.txt')
    routes.set('/', { body: makeListing({ path: '/', entries: [{ name: 'a', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    routes.set('/a', { body: makeListing({ path: '/a', entries: [{ name: 'b', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    routes.set('/a/b', { body: makeListing({ path: '/a/b', entries: [
      { name: 'c.txt', isDir: false, isSymlink: false, size: 10, mtime: null },
    ] }) })
    routes.set('/a/b/c.txt', { body: makeContent({ path: '/a/b/c.txt' }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('file-content-pre')).toBeTruthy())
    // The rail is rooted at /, with the target's ancestors expanded.
    expect(screen.getByTestId('rail-node-/a')).toBeTruthy()
  })

  // ── Rail integration (budget + root derivation) ─────────────────────────

  it('cold file bookmark costs exactly two requests', async () => {
    setLocation('/home/user/readme.txt')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
    routes.set('/home/user/readme.txt', { body: makeContent() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('file-content-pre')).toBeTruthy())
    // One batched call for the rail chain AND the parent listing, plus the
    // file content: TWO operations, independent of path depth.
    const batched = fetchMock.mock.calls.filter((c) => String(c[0]).includes('paths='))
    expect(batched.length).toBe(1)
    expect(new Set(requestedPaths()).size).toBe(2)
  })

  it('cold directory bookmark costs exactly one batched request', async () => {
    setLocation('/home/user')
    registerParent('/home/user', 'user')
    routes.set('/home/user', { body: makeListing() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('file-entry-readme.txt')).toBeTruthy())
    // The batched call carries the rail chain AND the parent listing.
    const batched = fetchMock.mock.calls.filter((c) => String(c[0]).includes('paths='))
    expect(batched.length).toBe(1)
  })

  it('reuses the parent listing when switching sibling files', async () => {
    // Start on a directory whose listing is the rail root, then open two of
    // its files in turn. Switching siblings must not refetch the listing.
    setLocation('/home/user')
    routes.set('/home/user', { body: makeListing() })
    routes.set('/home', {
      body: makeListing({
        path: '/home',
        entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }],
      }),
    })
    routes.set('/home/user/readme.txt', { body: makeContent() })
    routes.set('/home/user/script.sh', { body: makeContent({ path: '/home/user/script.sh' }) })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('file-entry-readme.txt')).toBeTruthy())

    // Open the first sibling.
    fireEvent.click(screen.getByTestId('file-entry-readme.txt'))
    await waitFor(() => expect(screen.getByTestId('file-content-pre')).toBeTruthy())

    // Return to /home/user (already cached — no fetch).
    const beforeBack = fetchMock.mock.calls.length
    fireEvent.click(screen.getByTestId('content-back'))
    await waitFor(() => expect(screen.getByTestId('file-entry-script.sh')).toBeTruthy())
    expect(fetchMock.mock.calls.length).toBe(beforeBack)

    // Opening the second sibling costs exactly one request: its content.
    fireEvent.click(screen.getByTestId('file-entry-script.sh'))
    await waitFor(() => expect(requestedPaths()).toContain('/home/user/script.sh'))
    expect(fetchMock.mock.calls.length).toBe(beforeBack + 1)
  })

  it('breadcrumb navigates to a path outside the rail root', async () => {
    setLocation('/home/user')
    registerParent('/home/user', 'user')
    routes.set('/home/user', { body: makeListing() })
    render(<FilesView />)
    await waitFor(() => expect(screen.getByTestId('breadcrumb-/home')).toBeTruthy())
    const pushSpy = vi.spyOn(window.history, 'pushState')
    fireEvent.click(screen.getByTestId('breadcrumb-/'))
    expect(pushSpy).toHaveBeenCalled()
    expect(pushSpy.mock.calls[0]![2] as string).toContain('path=' + encodeURIComponent('/'))
  })

  // ── Copy-path button (top of the page, right of the path) ──────────────

  describe('copy-path button', () => {
    /** Stub the Clipboard API; returns the array the writes land in. */
    function stubClipboard(): string[] {
      const written: string[] = []
      Object.defineProperty(navigator, 'clipboard', {
        value: { writeText: (t: string) => { written.push(t); return Promise.resolve() } },
        configurable: true,
        writable: true,
      })
      return written
    }

    it('sits to the right of the path at the top of the page', async () => {
      setLocation('/home/user')
      registerParent('/home/user', 'user')
      routes.set('/home/user', { body: makeListing() })
      render(<FilesView />)
      await waitFor(() => expect(screen.getByTestId('breadcrumb-/home/user')).toBeTruthy())

      const header = screen.getByTestId('breadcrumbs')
      const copyBtn = screen.getByTestId('copy-path')
      expect(header.contains(copyBtn)).toBe(true)
      // DOM order: the last breadcrumb precedes the copy button.
      const lastCrumb = screen.getByTestId('breadcrumb-/home/user')
      expect(lastCrumb.compareDocumentPosition(copyBtn) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    })

    it('copies the full directory path', async () => {
      setLocation('/home/user')
      registerParent('/home/user', 'user')
      routes.set('/home/user', { body: makeListing() })
      const written = stubClipboard()
      render(<FilesView />)
      await waitFor(() => expect(screen.getByTestId('copy-path')).toBeTruthy())

      fireEvent.click(screen.getByTestId('copy-path'))
      await waitFor(() => expect(written).toEqual(['/home/user']))
    })

    it('copies the full file path from the viewer', async () => {
      setLocation('/home/user/readme.txt')
      routes.set('/home/user', { body: makeListing() })
      routes.set('/home', { body: makeListing({ path: '/home', entries: [{ name: 'user', isDir: true, isSymlink: false, size: null, mtime: null }] }) })
      routes.set('/home/user/readme.txt', { body: makeContent() })
      const written = stubClipboard()
      render(<FilesView />)
      await waitFor(() => expect(screen.getByTestId('file-content-pre')).toBeTruthy())

      fireEvent.click(screen.getByTestId('copy-path'))
      await waitFor(() => expect(written).toEqual(['/home/user/readme.txt']))
    })

    it('copies the full path even when the breadcrumb trail is collapsed', async () => {
      // A deep path renders as `/ … / f`, so the visible crumbs no longer
      // spell the path out. Copy must still yield the whole thing.
      setLocation('/a/b/c/d/e/f')
      routes.set('/a/b/c/d/e/f', { body: makeListing({ path: '/a/b/c/d/e/f', entries: [] }) })
      routes.set('/a/b/c/d/e', { body: makeListing({ path: '/a/b/c/d/e', entries: [] }) })
      const written = stubClipboard()
      render(<FilesView />)
      await waitFor(() => expect(screen.getByTestId('breadcrumb-ellipsis')).toBeTruthy())

      fireEvent.click(screen.getByTestId('copy-path'))
      await waitFor(() => expect(written).toEqual(['/a/b/c/d/e/f']))
    })

    it('copies the resolved home path when the URL carries no path', async () => {
      setLocation()
      routes.set('', { body: makeListing({ path: '/home/user' }) })
      routes.set('/', { body: makeListing({ path: '/', entries: [] }) })
      const written = stubClipboard()
      render(<FilesView />)
      await waitFor(() => expect(screen.getByTestId('file-entry-readme.txt')).toBeTruthy())

      fireEvent.click(screen.getByTestId('copy-path'))
      // The full path of what is on screen, not the literal '/'.
      await waitFor(() => expect(written).toEqual(['/home/user']))
    })

    it('reports success in its accessible name, then does not navigate', async () => {
      setLocation('/home/user')
      registerParent('/home/user', 'user')
      routes.set('/home/user', { body: makeListing() })
      stubClipboard()
      render(<FilesView />)
      await waitFor(() => expect(screen.getByTestId('copy-path')).toBeTruthy())

      const pushSpy = vi.spyOn(window.history, 'pushState')
      const btn = screen.getByTestId('copy-path')
      expect(btn.getAttribute('aria-label')).toMatch(/copy/i)
      fireEvent.click(btn)
      await waitFor(() =>
        expect(screen.getByTestId('copy-path').getAttribute('aria-label')).toMatch(/copied/i),
      )
      expect(pushSpy).not.toHaveBeenCalled()
    })

    it('falls back to execCommand in a non-secure context', async () => {
      setLocation('/home/user')
      registerParent('/home/user', 'user')
      routes.set('/home/user', { body: makeListing() })
      Object.defineProperty(navigator, 'clipboard', { value: undefined, configurable: true, writable: true })
      const execSpy = vi.fn(() => true)
      document.execCommand = execSpy as unknown as typeof document.execCommand
      try {
        render(<FilesView />)
        await waitFor(() => expect(screen.getByTestId('copy-path')).toBeTruthy())
        fireEvent.click(screen.getByTestId('copy-path'))
        await waitFor(() => expect(execSpy).toHaveBeenCalledWith('copy'))
        await waitFor(() =>
          expect(screen.getByTestId('copy-path').getAttribute('aria-label')).toMatch(/copied/i),
        )
      } finally {
        document.execCommand = origExecCommand
      }
    })
  })
})
