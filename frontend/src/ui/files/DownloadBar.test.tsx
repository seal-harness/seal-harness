import { fireEvent, render, screen } from '@testing-library/react'
import type { ChunkedDownload, ChunkedState } from '../../core/files/chunked'
import { createStore } from '../../core/store'
import { DownloadBar } from './DownloadBar'

function fake(state: ChunkedState) {
  const calls: string[] = []
  const store = createStore<ChunkedState>(state)
  const download: ChunkedDownload = {
    ...store,
    start: async () => undefined,
    confirm: async () => undefined,
    cancel: () => { calls.push('cancel') },
    resume: async () => { calls.push('resume') },
    reset: () => { calls.push('reset'); store.set({ phase: 'idle' }) },
  }
  return { download, calls }
}

it('shows nothing while no download runs or one is still being asked about', () => {
  const { container, rerender } = render(<DownloadBar download={fake({ phase: 'idle' }).download} />)
  expect(container).toBeEmptyDOMElement()
  rerender(<DownloadBar download={fake({ phase: 'confirm', path: '/a', name: 'a', size: 9, limit: 1 }).download} />)
  expect(container).toBeEmptyDOMElement()
})

it('a running download shows its progress and Cancel, whatever the page shows', () => {
  const { download, calls } = fake({ phase: 'running', path: '/srv/big.bin', name: 'big.bin', done: 30, total: 100, bytesPerSecond: null, secondsLeft: null })
  render(<DownloadBar download={download} />)
  expect(screen.getByRole('progressbar', { name: 'Download progress' })).toHaveProperty('value', 30)
  expect(screen.getByText(/Downloading big\.bin/)).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Cancel' }))
  expect(calls).toEqual(['cancel'])
  expect(screen.queryByRole('button', { name: 'Close' })).toBeNull()
})

it('a stopped download offers Try again; a finished one says how it went and can be closed', () => {
  const stopped = fake({ phase: 'failed', path: '/a', name: 'a', done: 5, total: 10, message: 'network', canResume: true })
  const { unmount } = render(<DownloadBar download={stopped.download} />)
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }))
  expect(stopped.calls).toEqual(['resume'])
  unmount()
  const done = fake({ phase: 'done', path: '/a', name: 'a', savedAs: 'a', partial: false, total: 10 })
  const { container } = render(<DownloadBar download={done.download} />)
  expect(screen.getByRole('status')).toHaveTextContent('Downloaded a.')
  fireEvent.click(screen.getByRole('button', { name: 'Close' }))
  expect(done.calls).toEqual(['reset'])
  expect(container).toBeEmptyDOMElement()
})
