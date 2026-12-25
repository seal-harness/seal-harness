import { readFileSync } from 'node:fs'
import { fireEvent, render, screen } from '@testing-library/react'
import { LayoutContext } from '../shell/layout'
import { SitePreview } from './SitePreview'

const ROOT = '/srv/www'
const URL_FOR_INDEX = '/api/files/site/%2Fsrv%2Fwww/index.html'

function show(slim = false, warning: string | null = null, onDone = () => undefined) {
  const layout = { narrow: slim, slim, railOpen: false, showRail: () => undefined, hideRail: () => undefined }
  return render(
    <LayoutContext.Provider value={layout}>
      <SitePreview root={ROOT} url={URL_FOR_INDEX} warning={warning} onDone={onDone} />
    </LayoutContext.Provider>,
  )
}

it('the iframe is sandboxed with allow-same-origin and NOT allow-scripts', () => {
  // Pinned by reading the source: the attribute is the load-bearing half of
  // the scriptless guarantee (it survives navigation), so a refactor that
  // drops it must fail a test that cannot be satisfied by jsdom.
  const source = readFileSync('src/ui/files/SitePreview.tsx', 'utf8')
  // The whole attribute VALUE, not just a substring: `allow-scripts` in any
  // position would hand the previewed page its script back.
  const attr = source.match(/sandbox="([^"]*)"/)
  expect(attr?.[1]).toBe('allow-same-origin')
})

it('shows the root in the header with a Done control, and a frame titled for the root', () => {
  show()
  expect(screen.getByRole('heading', { name: ROOT })).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Done' })).toBeInTheDocument()
  const frame = screen.getByTitle(`Preview of ${ROOT}`)
  expect(frame.tagName).toBe('IFRAME')
  expect(frame).toHaveAttribute('src', URL_FOR_INDEX)
  expect(frame).toHaveAttribute('sandbox', 'allow-same-origin')
})

it('Done calls onDone', () => {
  let done = 0
  show(false, null, () => { done += 1 })
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  expect(done).toBe(1)
})

it('the heading takes focus when the preview opens (it is the pane the person just swapped in)', () => {
  show()
  const heading = screen.getByRole('heading', { name: ROOT })
  expect(heading).toHaveAttribute('tabindex', '-1')
  // the attribute alone would pass if the focus effect were deleted
  expect(document.activeElement).toBe(heading)
})

it('a warning strip is shown when the folder carries one — announced in slim, hidden from AT in wide', () => {
  const { unmount } = show(false, 'This directory contains sensitive files')
  const wide = screen.getByText('This directory contains sensitive files').closest('.files-warning')!
  expect(wide).toHaveAttribute('aria-hidden', 'true')
  unmount()

  show(true, 'This directory contains sensitive files')
  const slim = screen.getByText('This directory contains sensitive files').closest('.files-warning')!
  expect(slim).toHaveAttribute('role', 'status')
  expect(slim).not.toHaveAttribute('aria-hidden')
})

it('no warning strip when the folder carries none', () => {
  show()
  expect(document.querySelector('.files-warning')).toBeNull()
})
