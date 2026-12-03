import type { FileEntry } from '../api/files'
import type { HttpRequest, HttpResponse } from '../ports'
import { createFakePorts } from '../connection/fakePorts'
import { openFilesBrowser, visibleEntries } from './browser'

const dir = (name: string): FileEntry => ({ name, isDir: true, isSymlink: false, size: null, mtime: null })
const file = (name: string, size = 10): FileEntry => ({ name, isDir: false, isSymlink: false, size, mtime: '2026-11-30T10:00:00Z' })
const link = (name: string): FileEntry => ({ name, isDir: false, isSymlink: true, size: 4, mtime: null })

const listing = (path: string, entries: FileEntry[]) => ({ status: 200, body: { path, entries, truncated: false, warning: null } })
const notADir = { status: 400, body: { error: 'path is not a directory' } }

/** A host: folders by path, and the text of files. */
function host(folders: Record<string, FileEntry[]>, texts: Record<string, string> = {}) {
  const f = createFakePorts()
  f.answerHttp((req: HttpRequest): HttpResponse => {
    const url = new URL(req.path, 'http://x')
    const path = url.searchParams.get('path')
    if (url.pathname === '/api/files') {
      const p = path ?? '/home/user'
      if (folders[p]) return listing(p, folders[p])
      return texts[p] !== undefined ? notADir : { status: 404, body: { error: 'path not found' } }
    }
    if (url.pathname === '/api/files/content' && path && texts[path] !== undefined) {
      return { status: 200, body: { path, content: texts[path], truncated: false, linesRead: 1, isBinary: false } }
    }
    return { status: 404, body: { error: 'path not found' } }
  })
  return f
}

const HOME = { '/home/user': [file('b.txt'), dir('src'), file('.env'), dir('.git'), file('a.md')], '/home/user/src': [file('main.ts')] }
const flush = () => new Promise<void>((r) => setTimeout(r, 0))
const paths = (f: ReturnType<typeof createFakePorts>) => f.requests.map((r) => r.path)

it('with no path it lists the home folder, folders first and then by name', async () => {
  const f = host(HOME)
  const b = openFilesBrowser(f.ports)
  b.go(undefined)
  expect(b.get().folder).toEqual({ phase: 'loading', path: null, previous: null })
  await flush()
  const folder = b.get().folder
  expect(paths(f)).toEqual(['/api/files'])
  expect(folder.phase === 'ready' && folder.path).toBe('/home/user')
  expect(folder.phase === 'ready' && folder.entries.map((e) => e.name)).toEqual(['.git', 'src', '.env', 'a.md', 'b.txt'])
})

it('a folder path lists that folder', async () => {
  const f = host(HOME)
  const b = openFilesBrowser(f.ports)
  b.go('/home/user/src')
  await flush()
  expect(paths(f)).toEqual(['/api/files?path=%2Fhome%2Fuser%2Fsrc'])
  expect(b.get().folder).toMatchObject({ phase: 'ready', path: '/home/user/src' })
  expect(b.get().file).toBeNull()
})

it('a file path lists the folder holding it and shows the file', async () => {
  const f = host(HOME, { '/home/user/b.txt': 'hello' })
  const b = openFilesBrowser(f.ports)
  b.go('/home/user/b.txt')
  await flush()
  expect(b.get().folder).toMatchObject({ phase: 'ready', path: '/home/user' })
  expect(b.get().file).toMatchObject({ phase: 'ready', path: '/home/user/b.txt', name: 'b.txt', kind: 'text', entry: { size: 10 }, text: { content: 'hello' } })
})

it('opening a file of the shown folder reads only the file, and going back to the folder reads nothing', async () => {
  const f = host(HOME, { '/home/user/b.txt': 'hello' })
  const b = openFilesBrowser(f.ports)
  b.go('/home/user')
  await flush()
  f.requests.length = 0
  b.go('/home/user/b.txt')
  await flush()
  expect(paths(f)).toEqual(['/api/files/content?path=%2Fhome%2Fuser%2Fb.txt'])
  b.go('/home/user')
  expect(b.get().file).toBeNull()
  expect(paths(f)).toHaveLength(1)
})

it('an image is drawn by the page, so its text is never read', async () => {
  const f = host({ '/srv': [file('logo.png')] })
  const b = openFilesBrowser(f.ports)
  b.go('/srv')
  await flush()
  b.go('/srv/logo.png')
  expect(b.get().file).toMatchObject({ phase: 'ready', kind: 'image', text: null })
  expect(paths(f)).toEqual(['/api/files?path=%2Fsrv'])
})

it('a link is never followed, not even from an address', async () => {
  const f = host({ '/srv': [link('current')] }, { '/srv/current': 'secret' })
  const b = openFilesBrowser(f.ports)
  b.go('/srv/current')
  await flush()
  expect(b.get().file).toEqual({ phase: 'link', path: '/srv/current', name: 'current' })
  expect(paths(f).some((p) => p.startsWith('/api/files/content'))).toBe(false)
})

it('only the last place asked for is shown, however the answers arrive', async () => {
  const f = host(HOME)
  const answers: Record<string, () => void> = {}
  f.answerHttp((req) => new Promise((done) => {
    const p = new URL(req.path, 'http://x').searchParams.get('path')!
    answers[p] = () => done(listing(p, []))
  }))
  const b = openFilesBrowser(f.ports)
  b.go('/a')
  b.go('/b')
  answers['/b']!()
  await flush()
  answers['/a']!()
  await flush()
  expect(b.get().folder).toMatchObject({ phase: 'ready', path: '/b' })
})

it('while another folder loads, the rows shown before stay as they were', async () => {
  const f = host(HOME)
  const b = openFilesBrowser(f.ports)
  b.go('/home/user')
  await flush()
  const before = b.get().folder
  b.go('/home/user/src')
  expect(b.get().folder).toEqual({ phase: 'loading', path: '/home/user/src', previous: before })
})

it('a switched-off explorer and a missing folder say so', async () => {
  const f = host({})
  f.answerHttp(() => ({ status: 403, body: { error: 'file explorer disabled (gateway is not loopback)' } }))
  const b = openFilesBrowser(f.ports)
  b.go(undefined)
  await flush()
  expect(b.get().folder).toMatchObject({ phase: 'failed', path: null, problem: { kind: 'off' } })

  const g = host(HOME)
  const c = openFilesBrowser(g.ports)
  c.go('/gone')
  await flush()
  expect(c.get().folder).toMatchObject({ phase: 'failed', path: '/gone', problem: { kind: 'missing' } })
})

it('hidden entries show only when asked, and the choice is kept for the tab', () => {
  const f = host(HOME)
  const b = openFilesBrowser(f.ports)
  expect(b.get().showHidden).toBe(false)
  const all = HOME['/home/user']
  expect(visibleEntries(all, false).map((e) => e.name)).toEqual(['b.txt', 'src', 'a.md'])
  expect(visibleEntries(all, true)).toHaveLength(5)
  b.setShowHidden(true)
  expect(b.get().showHidden).toBe(true)
  expect(openFilesBrowser(f.ports).get().showHidden).toBe(true)
})

it('refresh reads the folder and the shown file again', async () => {
  const f = host(HOME, { '/home/user/b.txt': 'hello' })
  const b = openFilesBrowser(f.ports)
  b.go('/home/user/b.txt')
  await flush()
  f.requests.length = 0
  b.refresh()
  await flush()
  expect(paths(f)).toEqual(['/api/files?path=%2Fhome%2Fuser', '/api/files/content?path=%2Fhome%2Fuser%2Fb.txt'])
  expect(b.get().file).toMatchObject({ phase: 'ready', name: 'b.txt' })
})
