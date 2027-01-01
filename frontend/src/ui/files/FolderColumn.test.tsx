import { fireEvent, render, screen } from '@testing-library/react'
import type { FileEntry } from '../../core/api/files'
import { openFilesBrowser, type BrowserState } from '../../core/files/browser'
import { createFakePorts } from '../../core/connection/fakePorts'
import { FolderColumn } from './FolderColumn'

const file = (name: string): FileEntry => ({ name, isDir: false, isSymlink: false, size: 1, mtime: null })

it('a folder with sensitive files says so in a warning above its entries', () => {
  const entries = Array.from({ length: 50 }, (_, i) => file(`key${i}`))
  const state: BrowserState = {
    folder: { phase: 'ready', path: '/home/u/.ssh', entries, truncated: false, warning: 'This directory contains sensitive files', asOf: 0 },
    file: null,
    showHidden: false,
  }
  render(<FolderColumn state={state} browser={openFilesBrowser(createFakePorts().ports)} />)
  const warning = screen.getByText('This directory contains sensitive files').closest('.files-warning')!
  expect(warning).toHaveAttribute('role', 'status')
  const first = screen.getByRole('link', { name: /key0/ })
  expect(warning.compareDocumentPosition(first) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
})

const dir = (name: string): FileEntry => ({ name, isDir: true, isSymlink: false, size: null, mtime: null })
const link = (name: string): FileEntry => ({ name, isDir: false, isSymlink: true, size: 4, mtime: null })
const at = (entries: FileEntry[]): BrowserState => ({
  folder: { phase: 'ready', path: '/srv', entries, truncated: false, warning: null, asOf: 0 },
  file: null,
  showHidden: false,
})

it('folders and files are links to their place; a plain click stays on the page, a click with a modifier is left to the browser', () => {
  window.history.replaceState(null, '', '/files?path=%2Fsrv')
  render(<FolderColumn state={at([dir('sub'), file('a.txt'), link('out')])} browser={openFilesBrowser(createFakePorts().ports)} />)
  const sub = screen.getByRole('link', { name: /sub/ })
  expect(sub).toHaveAttribute('href', '/files?path=%2Fsrv%2Fsub')
  expect(screen.getByRole('link', { name: /a\.txt/ })).toHaveAttribute('href', '/files?path=%2Fsrv%2Fa.txt')
  expect(screen.queryByRole('link', { name: /out/ })).toBeNull()

  expect(fireEvent.click(sub, { ctrlKey: true })).toBe(true)
  expect(window.location.search).toBe('?path=%2Fsrv')
  expect(fireEvent.click(sub)).toBe(false)
  expect(window.location.search).toBe('?path=%2Fsrv%2Fsub')
})

it('a file row has its own Download; folders and links have none, and it is off while a download runs', () => {
  const asked: string[] = []
  const view = (busy: boolean) => <FolderColumn state={at([dir('sub'), file('a.txt'), link('out')])} browser={openFilesBrowser(createFakePorts().ports)}
    onDownload={(p) => asked.push(p)} downloading={busy} />
  const { rerender } = render(view(false))
  expect(screen.getAllByRole('button', { name: /^Download/ })).toHaveLength(1)
  fireEvent.click(screen.getByRole('button', { name: 'Download a.txt' }))
  expect(asked).toEqual(['/srv/a.txt'])
  rerender(view(true))
  expect(screen.getByRole('button', { name: 'Download a.txt' })).toBeDisabled()
})

it('the folder path above the list is links to each folder on the way', () => {
  window.history.replaceState(null, '', '/files?path=%2Fsrv%2Fsub')
  const state: BrowserState = { folder: { phase: 'ready', path: '/srv/sub', entries: [], truncated: false, warning: null, asOf: 0 }, file: null, showHidden: false }
  render(<FolderColumn state={state} browser={openFilesBrowser(createFakePorts().ports)} />)
  const srv = screen.getByRole('link', { name: 'srv' })
  expect(srv).toHaveAttribute('href', '/files?path=%2Fsrv')
  expect(screen.getByRole('link', { name: '/' })).toHaveAttribute('href', '/files?path=%2F')
  expect(fireEvent.click(srv, { metaKey: true })).toBe(true)
  expect(window.location.search).toBe('?path=%2Fsrv%2Fsub')
  expect(fireEvent.click(srv)).toBe(false)
  expect(window.location.search).toBe('?path=%2Fsrv')
})

it('a folder that is gone links to the home folder', () => {
  const state: BrowserState = { folder: { phase: 'failed', path: '/gone', problem: { kind: 'missing', text: 'gone' } }, file: null, showHidden: false }
  render(<FolderColumn state={state} browser={openFilesBrowser(createFakePorts().ports)} />)
  expect(screen.getByRole('link', { name: 'Go to your home folder' })).toHaveAttribute('href', '/files')
})

it('a folder the execution machine could not answer for offers Try again, and is not called off limits', () => {
  const onRefresh = vi.fn()
  const state: BrowserState = {
    folder: { phase: 'failed', path: '/srv', problem: { kind: 'machine', text: "Seal couldn't reach the execution machine." } },
    file: null,
    showHidden: false,
  }
  render(<FolderColumn state={state} browser={openFilesBrowser(createFakePorts().ports)} onRefresh={onRefresh} />)
  const alert = screen.getByRole('alert')
  expect(alert).toHaveTextContent("Seal couldn't reach the execution machine.")
  expect(alert.textContent).not.toMatch(/doesn't show this location|isn't allowed/)
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }))
  expect(onRefresh).toHaveBeenCalled()
})
