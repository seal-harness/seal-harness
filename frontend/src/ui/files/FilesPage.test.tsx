import { act, fireEvent, render, screen, within } from '@testing-library/react'
import type { FileEntry } from '../../core/api/files'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import { PortsProvider } from '../bind/core'
import { LayoutContext, type Layout } from '../shell/layout'
import { LiveProvider } from '../bind/live'
import { FilesPage } from './FilesPage'

const dir = (name: string): FileEntry => ({ name, isDir: true, isSymlink: false, size: null, mtime: null })
const file = (name: string): FileEntry => ({ name, isDir: false, isSymlink: false, size: 1, mtime: null })
const FOLDERS: Record<string, FileEntry[]> = {
  '/': [dir('home'), dir('srv')],
  '/home': [dir('user')],
  '/home/user': [dir('src'), dir('docs'), file('a.md')],
  '/home/user/src': [dir('lib'), file('main.ts')],
  '/home/user/src/lib': [file('x.ts')],
  '/home/user/docs': [],
  '/srv': [dir('app')],
  '/srv/app': [],
  '/srv/www': [file('index.html'), file('style.css'), file('notes.txt')],
  '/srv/nosite': [file('style.css')],
}

const flush = async () => { for (let i = 0; i < 4; i++) await act(() => new Promise<void>((r) => setTimeout(r, 0))) }

function host() {
  const f = createFakePorts()
  f.answerHttp((req) => {
    const url = new URL(req.path, 'http://x')
    const path = url.searchParams.get('path') ?? '/home/user'
    if (url.pathname === '/api/files/content') return { status: 200, body: { path, content: 'text\n', truncated: false, linesRead: 1, isBinary: false } }
    if (url.pathname === '/api/files/site-preview') return { status: 200, body: { url: `https://h:57289/s/tok/${(req.body as { file?: string }).file ?? 'index.html'}`, token: 'tok', origin: 'https://h:57289' } }
    const entries = FOLDERS[path]
    // A file is not a folder: the gateway answers 400 to listing it.
    return entries ? { status: 200, body: { path, entries, truncated: false, warning: null } } : { status: 400, body: { error: 'not a directory' } }
  })
  return f
}

/** A page-level render: the Files page reads the live connection's features. */
function mount(ports: ReturnType<typeof createFakePorts>['ports'], path?: string, features: string[] = ['site-preview'], slim = false) {
  const live = { features: createStore<readonly string[] | null>(features) } as unknown as LiveConnection
  const layout: Layout = { narrow: slim, slim, railOpen: false, showRail: () => undefined, hideRail: () => undefined }
  const page = (p = path) => (
    <LayoutContext.Provider value={layout}>
      <LiveProvider live={live}><PortsProvider ports={ports}><FilesPage path={p} /></PortsProvider></LiveProvider>
    </LayoutContext.Provider>
  )
  return { live, page, ...render(page()) }
}

const tree = () => screen.getByRole('navigation', { name: 'Folder tree' })
const row = (path: string) => tree().querySelector<HTMLElement>(`a.files-tree-row[title="${path}"]`)
/** The open folders in the tree, as shown. */
const open = () => [...tree().querySelectorAll('a.files-tree-row[aria-expanded="true"]')].map((a) => a.getAttribute('title'))

it('opened on a file, the tree is open down to its folder, which is marked; files are not in it', async () => {
  const f = host()
  mount(f.ports, "/home/user/src/main.ts")
  await flush()
  expect(open()).toEqual(['/home', '/home/user', '/home/user/src'])
  expect(row('/home/user/src')).toHaveAttribute('aria-current', 'true')
  expect(within(tree()).queryByText('main.ts')).toBeNull()
})

it('opened on the home folder, the tree is open down to it once it is known', async () => {
  const f = host()
  mount(f.ports)
  await flush()
  expect(open()).toEqual(['/home', '/home/user'])
  expect(row('/home/user')).toHaveAttribute('aria-current', 'true')
})

it('opened on a folder, the tree is open down to it and it is open too', async () => {
  const f = host()
  mount(f.ports, "/srv")
  await flush()
  expect(open()).toEqual(['/srv'])
  expect(row('/srv')).toHaveAttribute('aria-current', 'true')
})

it('after that the tree changes only by hand: going elsewhere by the list or the address opens and closes nothing', async () => {
  const f = host()
  const { rerender, page } = mount(f.ports, "/home/user/a.md")
  await flush()
  expect(open()).toEqual(['/home', '/home/user'])
  expect(row('/home/user')).toHaveAttribute('aria-current', 'true')
  // A folder closed by hand stays closed when the address moves into it.
  fireEvent.click(row('/home/user')!)
  await flush()
  expect(open()).toEqual(['/home'])
  for (const path of ['/home/user/src/lib/x.ts', '/srv/app', '/home/user/docs', '/']) {
    rerender(page(path))
    await flush()
    expect(open()).toEqual(['/home'])
  }
  // By hand it opens, as it was.
  fireEvent.click(row('/srv')!)
  await flush()
  expect(open()).toEqual(['/home', '/srv'])
})


// --- the static site preview -------------------------------------------------

const previewBtn = () => screen.queryByRole('button', { name: 'Preview site' })

it('Preview site is offered on a loaded folder when the server offers the preview', async () => {
  const f = host()
  mount(f.ports, '/srv/www')
  await flush()
  expect(previewBtn()).toBeInTheDocument()
})

it('Preview site is NOT offered when the server does not offer the feature (old gateway)', async () => {
  const f = host()
  mount(f.ports, '/srv/www', [])
  await flush()
  expect(previewBtn()).toBeNull()
})

it('Preview site is NOT offered while the listing failed (the explorer is off)', async () => {
  const f = createFakePorts()
  f.answerHttp(() => ({ status: 403, body: { error: 'file explorer disabled (gateway is not loopback)' } }))
  mount(f.ports, '/srv/www')
  await flush()
  expect(previewBtn()).toBeNull()
})

it('Preview site is NOT offered before the first listing has loaded', async () => {
  const f = createFakePorts()
  const held: (() => void)[] = []
  f.ports.http = (req) => new Promise((answer) => {
    held.push(() => answer({
      status: 200,
      body: { path: '/srv/www', entries: [file('index.html')], truncated: false, warning: null },
    }))
    void req
  })
  mount(f.ports, '/srv/www')
  await act(() => new Promise<void>((r) => setTimeout(r, 0)))
  expect(previewBtn()).toBeNull()
  held.forEach((release) => release())
  await flush()
  expect(previewBtn()).toBeInTheDocument()
})

it('pressing Preview site opens the site above the file pane, at index.html', async () => {
  const f = host()
  mount(f.ports, '/srv/www')
  await flush()
  fireEvent.click(previewBtn()!)
  await flush()
  const frame = screen.getByTitle('Preview of /srv/www')
  expect(frame).toHaveAttribute('src', '/api/files/site/%2Fsrv%2Fwww/index.html')
  expect(screen.getByRole('heading', { name: '/srv/www' })).toBeInTheDocument()
})

it('the preview replaces the file view while open; Done restores the file', async () => {
  const f = host()
  // opened on a file, so the pane is showing it at the moment of the press
  mount(f.ports, '/srv/www/index.html')
  await flush()
  expect(screen.getByRole('region', { name: 'File index.html' })).toBeInTheDocument()
  fireEvent.click(previewBtn()!)
  await flush()
  expect(screen.queryByRole('region', { name: 'File index.html' })).toBeNull()
  expect(screen.getByTitle('Preview of /srv/www')).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  await flush()
  expect(screen.queryByTitle('Preview of /srv/www')).toBeNull()
  expect(screen.getByRole('region', { name: 'File index.html' })).toBeInTheDocument()
})

it('an .html file gets an Open in new tab link to its page on the preview origin', async () => {
  const f = host()
  mount(f.ports, '/srv/www/index.html')
  await flush()
  const link = screen.getByRole('link', { name: 'Open index.html in a new tab' })
  expect(link).toHaveAttribute('href', 'https://h:57289/s/tok/index.html')
  expect(link).toHaveAttribute('target', '_blank')
})

it('a file that is not a page gets no such link, and nothing is minted for it', async () => {
  const f = host()
  const minted: unknown[] = []
  const answer = f.ports.http
  f.ports.http = async (req) => {
    if (req.path === '/api/files/site-preview') minted.push(req.body)
    return answer(req)
  }
  mount(f.ports, '/srv/www/notes.txt')
  await flush()
  expect(screen.queryByRole('link', { name: /in a new tab/ })).toBeNull()
  expect(minted).toEqual([])
})

it('no link is offered when the server cannot mint one (the preview origin is not running)', async () => {
  const f = host()
  const answer = f.ports.http
  f.ports.http = async (req) => (req.path === '/api/files/site-preview'
    ? { status: 503, body: { error: 'the preview origin is not running' } }
    : answer(req))
  mount(f.ports, '/srv/www/index.html')
  await flush()
  expect(screen.queryByRole('link', { name: /in a new tab/ })).toBeNull()
})

it('Done puts the focus back on the Preview site button', async () => {
  const f = host()
  mount(f.ports, '/srv/www')
  await flush()
  const btn = previewBtn()!
  btn.focus()
  fireEvent.click(btn)
  await flush()
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  await flush()
  expect(document.activeElement).toBe(previewBtn())
})

it('a folder with no index.html shows the no-index message and NO frame', async () => {
  const f = host()
  mount(f.ports, '/srv/nosite')
  await flush()
  fireEvent.click(previewBtn()!)
  await flush()
  expect(screen.queryByTitle(/Preview of/)).toBeNull()
  expect(screen.getByText('No index.html in /srv/nosite.')).toBeInTheDocument()
  expect(screen.getByText('Choose the folder that holds the site and press Preview site.')).toBeInTheDocument()
})

it('choosing another folder closes the preview', async () => {
  const f = host()
  const { rerender, page } = mount(f.ports, '/srv/www')
  await flush()
  fireEvent.click(previewBtn()!)
  await flush()
  expect(screen.getByTitle('Preview of /srv/www')).toBeInTheDocument()
  rerender(page('/srv'))
  await flush()
  expect(screen.queryByTitle(/Preview of/)).toBeNull()
})

it('in a narrow window the preview is the editor step, so the list is not drawn beside it', async () => {
  // The slim step is what stops the frame leaking beside the folder list.
  const f = host()
  mount(f.ports, '/srv/www', ['site-preview'], true)
  await flush()
  const steps = document.querySelector('.steps')!
  expect(steps.className).toContain('is-list')
  fireEvent.click(previewBtn()!)
  await flush()
  expect(steps.className).toContain('is-editor')
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  await flush()
  expect(steps.className).toContain('is-list')
})

it('a preview is closed by navigating away and back to the same folder', async () => {
  // Comparing the stored root alone would reopen the preview on the way back
  // without a press: navigating to another folder sets folder.path while
  // loading, so the root would match again.
  const f = host()
  const { rerender, page } = mount(f.ports, '/srv/www')
  await flush()
  fireEvent.click(previewBtn()!)
  await flush()
  expect(screen.getByTitle('Preview of /srv/www')).toBeInTheDocument()
  rerender(page('/srv'))
  await flush()
  expect(screen.queryByTitle(/Preview of/)).toBeNull()
  rerender(page('/srv/www'))
  await flush()
  expect(screen.queryByTitle(/Preview of/)).toBeNull()
  // and the control is offered again, so the person can reopen it deliberately
  expect(previewBtn()).toBeInTheDocument()
})

it('Done returns the focus to the button in a narrow window too, where the button is hidden until the list is the step again', async () => {
  const f = host()
  mount(f.ports, '/srv/www', ['site-preview'], true)
  await flush()
  const btn = previewBtn()!
  btn.focus()
  fireEvent.click(btn)
  await flush()
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  await flush()
  expect(document.activeElement).toBe(previewBtn())
})
