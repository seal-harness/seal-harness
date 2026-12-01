import { render, screen } from '@testing-library/react'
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
  render(<FolderColumn state={state} browser={openFilesBrowser(createFakePorts().ports)} now={0} />)
  const warning = screen.getByText('This directory contains sensitive files').closest('.files-warning')!
  expect(warning).toHaveAttribute('role', 'status')
  const first = screen.getByRole('button', { name: /key0/ })
  expect(warning.compareDocumentPosition(first) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
})
