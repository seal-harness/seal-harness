import { render } from '@testing-library/react'
import { Markdown } from './Markdown'

function show(text: string): HTMLElement {
  return render(<Markdown text={text} />).container
}

it('draws text, code, lists and code blocks with the design classes', () => {
  const page = show('**Bold** and `make check`\n\n- one\n- two\n\n```sh\nmake test\n```')
  expect(page.querySelector('p.msg-body strong.strong')).toHaveTextContent('Bold')
  expect(page.querySelector('p.msg-body code.code')).toHaveTextContent('make check')
  expect(page.querySelectorAll('ul.msg-body > li')).toHaveLength(2)
  expect(page.querySelector('pre.codeblock')).toHaveTextContent('make test')
})

it('keeps raw HTML as text', () => {
  const page = show('<img src=x onerror=alert(1)> <script>alert(2)</script>')
  expect(page.querySelector('img, script')).toBeNull()
  expect(page).toHaveTextContent('<img src=x onerror=alert(1)> <script>alert(2)</script>')
})

it('turns an image into a link and never loads it', () => {
  const page = show('![chart](https://example.com/chart.png)')
  expect(page.querySelector('img')).toBeNull()
  const link = page.querySelector('a')
  expect(link).toHaveAttribute('href', 'https://example.com/chart.png')
  expect(link).toHaveAttribute('rel', 'noopener noreferrer nofollow')
})

it('shows links with an unsafe target or to the download route as text', () => {
  const page = show('[a](javascript:alert(1)) [b](/api/files/download?path=x)')
  expect(page.querySelector('a')).toBeNull()
  expect(page).toHaveTextContent('[a](javascript:alert(1)) [b](/api/files/download?path=x)')
})

it('keeps the page elements of finished blocks while a reply grows', () => {
  const { container, rerender } = render(<Markdown text={'First part.\n\nSec'} streaming />)
  const first = container.querySelector('p')
  rerender(<Markdown text={'First part.\n\nSecond part.'} streaming />)
  expect(container.querySelector('p')).toBe(first)
  expect(container).toHaveTextContent('Second part.')
  expect(container.firstElementChild).toHaveAttribute('aria-busy', 'true')
})

it('keeps ordinary links clickable, and shows a link to this page’s own /api/ as text with its target', () => {
  const own = `${window.location.origin}/api/files/download?path=/a`
  const page = show(`[docs](https://example.com/api/docs) [session](/sessions/1) [x](${own})`)
  const links = [...page.querySelectorAll('a')].map((a) => a.getAttribute('href'))
  expect(links).toEqual(['https://example.com/api/docs', '/sessions/1'])
  expect(page).toHaveTextContent(`x (${own})`)
})

it('with inert links, shows every link as text with its target and makes none clickable', () => {
  const page = render(<Markdown text={'See [the guide](https://example.com/guide) and <https://example.com/raw>.'} links="inert" />).container
  expect(page.querySelector('a')).toBeNull()
  expect(page).toHaveTextContent('See the guide (https://example.com/guide) and')
  expect(page.querySelector('[title="https://example.com/guide"]')).toHaveTextContent('the guide')
})

it('opens a bare host path in the Files page, and leaves an in-app place and another host alone', () => {
  const page = show('[notes](/Users/you/work/notes.md) [a session](/sessions/1) [outside](https://example.com/x)')
  const links = [...page.querySelectorAll('a')].map((a) => a.getAttribute('href'))
  expect(links).toEqual([
    '/files?path=%2FUsers%2Fyou%2Fwork%2Fnotes.md',
    '/sessions/1',
    'https://example.com/x',
  ])
  expect(page.querySelector('a')).toHaveAttribute('target', '_blank')
  expect(page).toHaveTextContent('notes')
})
