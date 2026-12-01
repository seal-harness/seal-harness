import { act, fireEvent, render, screen, within } from '@testing-library/react'
import type { FileEntry } from '../../core/api/files'
import { createFakePorts } from '../../core/connection/fakePorts'
import { openFolderTree } from '../../core/files/tree'
import { FolderTree } from './FolderTree'

const dir = (name: string): FileEntry => ({ name, isDir: true, isSymlink: false, size: null, mtime: null })
const file = (name: string): FileEntry => ({ name, isDir: false, isSymlink: false, size: 1, mtime: null })
const link = (name: string): FileEntry => ({ name, isDir: false, isSymlink: true, size: 4, mtime: null })
const FOLDERS: Record<string, FileEntry[]> = { '/': [dir('srv'), file('notes'), link('data')], '/srv': [file('a.txt')] }

const flush = () => act(() => new Promise<void>((r) => setTimeout(r, 0)))

it('folders open and close in place and lead there; a file leads there; a link is listed but not a link', async () => {
  const f = createFakePorts()
  f.answerHttp((req) => {
    const path = new URL(req.path, 'http://x').searchParams.get('path') ?? ''
    return { status: 200, body: { path, entries: FOLDERS[path] ?? [], truncated: false, warning: null } }
  })
  const tree = openFolderTree(f.ports)
  tree.start()
  const went: string[] = []
  render(<FolderTree tree={tree} showHidden={false} selected="/notes" onOpen={(p) => went.push(p)} />)
  await flush()
  const nav = screen.getByRole('navigation', { name: 'Folder tree' })
  const srv = within(nav).getByRole('link', { name: 'srv' })
  expect(srv).toHaveAttribute('aria-expanded', 'false')
  expect(within(nav).getByRole('link', { name: 'notes' })).toHaveAttribute('aria-current', 'true')
  expect(within(nav).queryByRole('link', { name: 'data' })).toBeNull()
  expect(within(nav).getByText('data')).toBeInTheDocument()

  fireEvent.click(srv)
  await flush()
  expect(srv).toHaveAttribute('aria-expanded', 'true')
  expect(within(nav).getByRole('link', { name: 'a.txt' })).toBeInTheDocument()
  fireEvent.click(within(nav).getByRole('link', { name: 'a.txt' }))
  fireEvent.click(srv)
  expect(srv).toHaveAttribute('aria-expanded', 'false')
  expect(within(nav).queryByRole('link', { name: 'a.txt' })).toBeNull()
  expect(went).toEqual(['/srv', '/srv/a.txt', '/srv'])
})

it('every row is a link to its place; a click with a modifier is left to the browser and changes nothing here', async () => {
  const f = createFakePorts()
  f.answerHttp((req) => {
    const path = new URL(req.path, 'http://x').searchParams.get('path') ?? ''
    return { status: 200, body: { path, entries: FOLDERS[path] ?? [], truncated: false, warning: null } }
  })
  const tree = openFolderTree(f.ports)
  tree.start()
  const went: string[] = []
  render(<FolderTree tree={tree} showHidden={false} selected={null} onOpen={(p) => went.push(p)} />)
  await flush()
  const nav = screen.getByRole('navigation', { name: 'Folder tree' })
  const srv = within(nav).getByRole('link', { name: 'srv' })
  expect(srv).toHaveAttribute('href', '/files?path=%2Fsrv')
  expect(within(nav).getByRole('link', { name: 'notes' })).toHaveAttribute('href', '/files?path=%2Fnotes')
  expect(fireEvent.click(srv, { metaKey: true })).toBe(true)
  await flush()
  expect(srv).toHaveAttribute('aria-expanded', 'false')
  expect(went).toEqual([])
})
