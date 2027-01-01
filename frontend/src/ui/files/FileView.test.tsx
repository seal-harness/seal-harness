import { fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import type { FileEntry, FileText } from '../../core/api/files'
import type { FileView as File } from '../../core/files/browser'
import { createChunkedDownload } from '../../core/files/chunked'
import { createFakePorts } from '../../core/connection/fakePorts'
import { DownloadConfirm } from './DownloadConfirm'
import { FileView } from './FileView'

const entry = (size: number): FileEntry => ({ name: 'x', isDir: false, isSymlink: false, size, mtime: null })
const text = (content: string, more: Partial<FileText> = {}): FileText => ({ path: '/p', content, truncated: false, linesRead: content.split('\n').length, isBinary: false, ...more })
const ready = (name: string, kind: 'text' | 'markdown' | 'json' | 'image', t: FileText | null, size = 10): File =>
  ({ phase: 'ready', path: `/srv/${name}`, name, kind, entry: entry(size), text: t })

function show(file: File, siteUrl?: string) {
  const download = createChunkedDownload({ ports: createFakePorts().ports, sha256: async () => '', save: () => undefined })
  return render(<FileView file={file} download={download} siteUrl={siteUrl} />)
}

it('text is shown as written, and a file cut short says so', () => {
  show(ready('notes.txt', 'text', text('<b>hi</b>', { truncated: true })))
  expect(screen.getByLabelText('Text of notes.txt')).toHaveTextContent('<b>hi</b>')
  expect(screen.getByText('Only the first 128.0 KB is shown. Download it for the whole file.')).toBeInTheDocument()
})

it('Markdown is shown as written at first, and Rendered draws it with links as text only', () => {
  show(ready('README.md', 'markdown', text('# Title\n\nSome *words*, [a link](/api/x/../files/download?path=/a) and [docs](https://example.com/docs)')))
  expect(screen.getByRole('button', { name: 'Source' })).toHaveAttribute('aria-pressed', 'true')
  expect(screen.getByLabelText('Text of README.md')).toHaveTextContent('# Title')
  expect(screen.queryByRole('heading', { name: 'Title' })).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Rendered' }))
  expect(screen.getByRole('button', { name: 'Rendered' })).toHaveAttribute('aria-pressed', 'true')
  const rendered = screen.getByRole('document', { name: 'README.md, rendered' })
  expect(within(rendered).getByRole('heading', { name: 'Title' })).toBeInTheDocument()
  expect(rendered.querySelector('a')).toBeNull()
  expect(rendered).toHaveTextContent('docs (https://example.com/docs)')
  expect(screen.queryByLabelText('Text of README.md')).toBeNull()
})

it('JSON is laid out when it parses, and shown as written with a note when it does not', () => {
  const { unmount } = show(ready('a.json', 'json', text('{"a":1}')))
  expect(screen.getByLabelText('Text of a.json').textContent).toBe('{\n  "a": 1\n}')
  unmount()
  show(ready('b.json', 'json', text('{"a":')))
  expect(screen.getByLabelText('Text of b.json').textContent).toBe('{"a":')
  expect(screen.getByText("Shown as written: this isn't valid JSON.")).toBeInTheDocument()
})

it('an image is drawn from the gateway and opens large', () => {
  show(ready('logo.png', 'image', null))
  expect(screen.getByRole('img', { name: 'logo.png' })).toHaveAttribute('src', '/api/files/download?path=%2Fsrv%2Flogo.png&inline=1')
  fireEvent.click(screen.getByRole('button', { name: 'Open logo.png large' }))
  expect(screen.getByRole('dialog', { name: 'logo.png' })).toBeInTheDocument()
})

it('the large image has no new-tab link, and its Download fetches the file in checked chunks, not through a link', async () => {
  const fake = createFakePorts()
  const asked: string[] = []
  fake.answerHttp((req) => { asked.push(req.path); return { status: 500, body: { error: 'no' } } })
  const download = createChunkedDownload({ ports: fake.ports, sha256: async () => '', save: () => undefined })
  const { container } = render(<FileView file={ready('logo.svg', 'image', null)} download={download} />)
  fireEvent.click(screen.getByRole('button', { name: 'Open logo.svg large' }))
  const dialog = screen.getByRole('dialog', { name: 'logo.svg' })
  expect(dialog.querySelector('a')).toBeNull()
  expect(dialog.querySelector('[target="_blank"]')).toBeNull()
  expect(container.querySelectorAll('a[href^="/api/files"]')).toHaveLength(0)
  fireEvent.click(within(dialog).getByRole('button', { name: 'Download logo.svg' }))
  await waitFor(() => expect(asked).toContain('/api/files/download/manifest?path=%2Fsrv%2Flogo.svg'))
})

it('an image too large to preview is not requested', () => {
  show(ready('huge.png', 'image', null, 40 * 1024 * 1024))
  expect(screen.queryByRole('img')).toBeNull()
  expect(screen.getByText('Too large to preview (over 32.0 MB). Download it instead.')).toBeInTheDocument()
})

it('a page gets an Open in new tab link to its preview-origin address; no other file does', () => {
  const { unmount } = show(ready('index.html', 'text', text('<h1>hi</h1>')), 'https://h:57289/s/tok/index.html')
  const link = screen.getByRole('link', { name: 'Open index.html in a new tab' })
  expect(link).toHaveAttribute('href', 'https://h:57289/s/tok/index.html')
  expect(link).toHaveAttribute('target', '_blank')
  expect(link).toHaveAttribute('rel', 'noopener noreferrer')
  unmount()
  // A page with no origin minted yet has no link, and neither has a non-page.
  show(ready('index.html', 'text', text('<h1>hi</h1>')))
  expect(screen.queryByRole('link', { name: /in a new tab/ })).toBeNull()
  show(ready('style.css', 'text', text('body{}')), 'https://h:57289/s/tok/style.css')
  expect(screen.queryByRole('link', { name: /in a new tab/ })).toBeNull()
})

it('a binary file and a link say why they are not shown; a link has no Download', () => {
  const { unmount } = show(ready('a.bin', 'text', text('', { isBinary: true })))
  expect(screen.getByText("This file isn't text. Download it to open it.")).toBeInTheDocument()
  unmount()
  show({ phase: 'link', path: '/srv/current', name: 'current' })
  expect(screen.getByText("current is a link. Links aren't followed here, so it isn't shown.")).toBeInTheDocument()
  expect(screen.queryByRole('button', { name: 'Download' })).toBeNull()
})

it('the size question offers all of it, only the start, or nothing', () => {
  const chose: string[] = []
  render(<DownloadConfirm name="data.bin" size={3_200_000_000} limit={268_435_456}
    onAll={() => chose.push('all')} onStart={() => chose.push('start')} onCancel={() => chose.push('cancel')} />)
  expect(screen.getByRole('dialog', { name: 'data.bin is 3.0 GB. Download it all?' })).toBeInTheDocument()
  expect(screen.getByText('Files over 256.0 MB ask first.', { exact: false })).toBeInTheDocument()
  expect(screen.getByText('Only the first 256.0 MB is saved, as data.bin.256.0 MB-of-3.0 GB.partial. A partial file is unusable for archives, installers or media.')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Cancel' })).toHaveFocus()
  fireEvent.click(screen.getByRole('button', { name: 'Only the first 256.0 MB' }))
  fireEvent.click(screen.getByRole('button', { name: 'Download all' }))
  fireEvent.keyDown(screen.getByRole('dialog'), { key: 'Escape' })
  expect(chose).toEqual(['start', 'all', 'cancel'])
})

it('the size question keeps the focus inside, cancels on Escape from anywhere, and gives the focus back', () => {
  const chose: string[] = []
  const before = document.createElement('button')
  document.body.appendChild(before)
  before.focus()
  const { unmount } = render(<DownloadConfirm name="data.bin" size={3_200_000_000} limit={268_435_456}
    onAll={() => chose.push('all')} onStart={() => chose.push('start')} onCancel={() => chose.push('cancel')} />)
  const cancel = screen.getByRole('button', { name: 'Cancel' })
  const all = screen.getByRole('button', { name: 'Download all' })
  all.focus()
  fireEvent.keyDown(all, { key: 'Tab' })
  expect(cancel).toHaveFocus()
  fireEvent.keyDown(cancel, { key: 'Tab', shiftKey: true })
  expect(all).toHaveFocus()
  fireEvent.keyDown(window, { key: 'Escape' })
  expect(chose).toEqual(['cancel'])
  unmount()
  expect(before).toHaveFocus()
  before.remove()
})

it('the size question gives the focus back to the button that asked, even when that button lost it while the file was looked up', () => {
  const opener = document.createElement('button')
  document.body.appendChild(opener)
  // The opener was disabled while the manifest loaded, so the focus fell to the page.
  expect(document.activeElement).toBe(document.body)
  const { unmount } = render(<DownloadConfirm name="data.bin" size={3_200_000_000} limit={268_435_456} returnTo={opener}
    onAll={() => undefined} onStart={() => undefined} onCancel={() => undefined} />)
  expect(screen.getByRole('button', { name: 'Cancel' })).toHaveFocus()
  unmount()
  expect(opener).toHaveFocus()
  opener.remove()
})
