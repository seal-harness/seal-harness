import { afterEach, expect, it } from 'vitest'
import { page, userEvent } from 'vitest/browser'
import { cleanup, render } from '@testing-library/react'
import type { FileEntry } from '../../core/api/files'
import { createFakePorts } from '../../core/connection/fakePorts'
import { openFilesBrowser, type BrowserState } from '../../core/files/browser'
import { FolderColumn } from './FolderColumn'
import '../../styles/fonts.css'
import '../../styles/seal.css'
import '../../styles/app.css'

const LONG_AGO = '2025-12-30T14:08:00Z'
const LONG = 'a-rather-long-file-name-for-the-quarterly-report-of-2026-final-version.pdf'
const entries: FileEntry[] = [
  { name: 'sub', isDir: true, isSymlink: false, size: null, mtime: '2025-01-02T08:00:00Z' },
  { name: LONG, isDir: false, isSymlink: false, size: 123_456_789, mtime: LONG_AGO },
  { name: 'a.txt', isDir: false, isSymlink: false, size: 1023, mtime: new Date().toISOString() },
]
const state: BrowserState = { folder: { phase: 'ready', path: '/srv', entries, truncated: false, warning: null, asOf: Date.now() }, file: null, showHidden: false }

function mount(slim: boolean) {
  render(
    <div className={`seal-app seal seal-light app${slim ? ' is-slim' : ''}`} style={{ height: '100vh' }}>
      <main className="main files"><div className="files-body"><div className="steps is-list">
        <FolderColumn state={state} browser={openFilesBrowser(createFakePorts().ports)} onDownload={() => undefined} />
      </div></div></main>
    </div>,
  )
}

afterEach(cleanup)

const row = (name: string) => [...document.querySelectorAll<HTMLElement>('a.lrow')].find((a) => a.querySelector('.files-name')?.textContent === name)!
const width = (el: Element | null) => el!.getBoundingClientRect().width
/** The part of a row its content is laid out in: the row less its padding. */
function inner(el: HTMLElement): number {
  const s = getComputedStyle(el)
  return el.clientWidth - parseFloat(s.paddingLeft) - parseFloat(s.paddingRight)
}

for (const [label, slim, viewport] of [['a wide window', false, 1280], ['a phone', true, 375]] as const) {
  it(`on ${label} the name has most of the row, and size and date are narrow columns`, async () => {
    await page.viewport(viewport, 800)
    mount(slim)
    const long = row(LONG)
    const name = long.querySelector('.files-name')!
    expect(width(name) / inner(long)).toBeGreaterThanOrEqual(0.5)
    expect(width(long.querySelector('.files-size'))).toBeLessThanOrEqual(64)
    expect(width(long.querySelector('.files-date'))).toBeLessThanOrEqual(64)
    // Narrow, but never so narrow that the size or the date is cut.
    for (const c of long.querySelectorAll<HTMLElement>('.files-size, .files-date')) expect(c.scrollWidth).toBeLessThanOrEqual(c.clientWidth)
    // Every row's columns line up: the size of one sits over the size of the next.
    const short = row('a.txt')
    expect(short.querySelector('.files-size')!.getBoundingClientRect().right).toBeCloseTo(long.querySelector('.files-size')!.getBoundingClientRect().right, 0)
    expect(getComputedStyle(long.querySelector('.files-size')!).textAlign).toBe('right')
    // The size, and when it changed: shown short, the full time on hover.
    expect(long.querySelector('.files-size')).toHaveTextContent('117.7 MB')
    expect(long.querySelector('.files-date')).toHaveAttribute('title', new Date(LONG_AGO).toLocaleString())
  })
}

it('a name cut short ends in an ellipsis and gives its full name on hover; one that fits needs no title', async () => {
  await page.viewport(1280, 800)
  mount(false)
  const name = row(LONG).querySelector<HTMLElement>('.files-name')!
  expect(name.scrollWidth).toBeGreaterThan(name.clientWidth)
  expect(getComputedStyle(name).textOverflow).toBe('ellipsis')
  await userEvent.hover(name)
  expect(name).toHaveAttribute('title', LONG)
  const fits = row('a.txt').querySelector<HTMLElement>('.files-name')!
  await userEvent.hover(fits)
  expect(fits).not.toHaveAttribute('title')
})
