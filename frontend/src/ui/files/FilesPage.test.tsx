import { act, fireEvent, render, screen, within } from '@testing-library/react'
import type { FileEntry } from '../../core/api/files'
import { createFakePorts } from '../../core/connection/fakePorts'
import { PortsProvider } from '../bind/core'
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
}

const flush = async () => { for (let i = 0; i < 4; i++) await act(() => new Promise<void>((r) => setTimeout(r, 0))) }

function host() {
  const f = createFakePorts()
  f.answerHttp((req) => {
    const url = new URL(req.path, 'http://x')
    const path = url.searchParams.get('path') ?? '/home/user'
    if (url.pathname === '/api/files/content') return { status: 200, body: { path, content: 'text\n', truncated: false, linesRead: 1, isBinary: false } }
    const entries = FOLDERS[path]
    // A file is not a folder: the gateway answers 400 to listing it.
    return entries ? { status: 200, body: { path, entries, truncated: false, warning: null } } : { status: 400, body: { error: 'not a directory' } }
  })
  return f
}

const tree = () => screen.getByRole('navigation', { name: 'Folder tree' })
const row = (path: string) => tree().querySelector<HTMLElement>(`a.files-tree-row[title="${path}"]`)
/** The open folders in the tree, as shown. */
const open = () => [...tree().querySelectorAll('a.files-tree-row[aria-expanded="true"]')].map((a) => a.getAttribute('title'))

it('opened on a file, the tree is open down to its folder, which is marked; files are not in it', async () => {
  const f = host()
  render(<PortsProvider ports={f.ports}><FilesPage path="/home/user/src/main.ts" /></PortsProvider>)
  await flush()
  expect(open()).toEqual(['/home', '/home/user', '/home/user/src'])
  expect(row('/home/user/src')).toHaveAttribute('aria-current', 'true')
  expect(within(tree()).queryByText('main.ts')).toBeNull()
})

it('opened on the home folder, the tree is open down to it once it is known', async () => {
  const f = host()
  render(<PortsProvider ports={f.ports}><FilesPage /></PortsProvider>)
  await flush()
  expect(open()).toEqual(['/home', '/home/user'])
  expect(row('/home/user')).toHaveAttribute('aria-current', 'true')
})

it('opened on a folder, the tree is open down to it and it is open too', async () => {
  const f = host()
  render(<PortsProvider ports={f.ports}><FilesPage path="/srv" /></PortsProvider>)
  await flush()
  expect(open()).toEqual(['/srv'])
  expect(row('/srv')).toHaveAttribute('aria-current', 'true')
})

it('after that the tree changes only by hand: going elsewhere by the list or the address opens and closes nothing', async () => {
  const f = host()
  const { rerender } = render(<PortsProvider ports={f.ports}><FilesPage path="/home/user/a.md" /></PortsProvider>)
  await flush()
  expect(open()).toEqual(['/home', '/home/user'])
  expect(row('/home/user')).toHaveAttribute('aria-current', 'true')
  // A folder closed by hand stays closed when the address moves into it.
  fireEvent.click(row('/home/user')!)
  await flush()
  expect(open()).toEqual(['/home'])
  for (const path of ['/home/user/src/lib/x.ts', '/srv/app', '/home/user/docs', '/']) {
    rerender(<PortsProvider ports={f.ports}><FilesPage path={path} /></PortsProvider>)
    await flush()
    expect(open()).toEqual(['/home'])
  }
  // By hand it opens, as it was.
  fireEvent.click(row('/srv')!)
  await flush()
  expect(open()).toEqual(['/home', '/srv'])
})
