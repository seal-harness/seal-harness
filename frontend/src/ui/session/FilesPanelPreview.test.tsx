import { fireEvent, render, screen } from '@testing-library/react'
import { createDownload } from '../../core/files/download'
import type { FileState } from '../../core/files/panel'
import { FilesPanelPreview } from './FilesPanelPreview'

const file = (content: string, more: Partial<{ isBinary: boolean; truncated: boolean }> = {}): FileState => ({
  phase: 'ready', path: '/w/s1/notes.md', name: 'notes.md', size: 2100,
  text: { path: '/w/s1/notes.md', content, truncated: false, linesRead: 1, isBinary: false, ...more },
})
const download = () => createDownload(() => new Promise(() => {}))

it('shows file content as plain text, never as HTML or Markdown', () => {
  const { container } = render(<FilesPanelPreview file={file('# Title <b>bold</b> [x](javascript:alert(1))')} download={download()} onDownload={() => {}} />)
  expect(screen.getByLabelText('Text of notes.md')).toHaveTextContent('# Title <b>bold</b> [x](javascript:alert(1))')
  expect(container.querySelector('b, h1, a')).toBeNull()
})

it('a refused clipboard says it could not copy, never "copied"', async () => {
  Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText: () => Promise.reject(new Error('denied')) } })
  render(<FilesPanelPreview file={file('x')} download={download()} onDownload={() => {}} />)
  fireEvent.click(screen.getByRole('button', { name: 'Copy path' }))
  expect(await screen.findByText(/Couldn't copy/)).toBeInTheDocument()
  expect(screen.queryByText(/copied/i)).toBeNull()
})

it('while a download runs, Download is off; a binary file offers only the download', () => {
  const d = download()
  void d.start('/w/s1/notes.md')
  render(<FilesPanelPreview file={file('\0\0', { isBinary: true })} download={d} onDownload={() => {}} />)
  expect(screen.getByRole('button', { name: 'Download' })).toBeDisabled()
  expect(screen.getByText(/isn't text/)).toBeInTheDocument()
  expect(screen.queryByLabelText('Text of notes.md')).toBeNull()
})
