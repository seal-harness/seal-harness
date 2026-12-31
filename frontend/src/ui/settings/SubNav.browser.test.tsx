/**
 * The Settings menu's group headings, measured rather than asserted by class
 * name.
 *
 * A heading names the items under it, so it has to be read first. It was drawn
 * at 12px over 14px items — smaller and fainter than what it headed. Measured
 * in a real browser because `seal.css` decides both sizes (`.seal .subnav-group`
 * 12px, `.seal .subnav-item` 14px) and `app.css` overrides the heading's size:
 * jsdom does not compute the cascade, so a class-name assertion would pass
 * whatever size the stylesheets end up giving. Rendered outside a `.seal`
 * wrapper neither rule applies at all, hence the wrapper, as
 * `buttons.browser.test.tsx` does.
 */
import '../../styles/fonts.css'
import '../../styles/seal.css'
import '../../styles/app.css'
import { afterEach, expect, it } from 'vitest'
import { cleanup, render } from '@testing-library/react'
import { SubNav } from './SubNav'

afterEach(cleanup)

/** Font size in px and weight as a number, as the browser computes them. */
function type(el: Element) {
  const cs = getComputedStyle(el)
  return { size: parseFloat(cs.fontSize), weight: Number(cs.fontWeight) }
}

it('a group heading is larger and heavier than the items it heads', () => {
  const { container } = render(
    <div className="seal-app seal seal-light app">
      <SubNav active="agents" />
    </div>,
  )
  const headings = [...container.querySelectorAll<HTMLElement>('.subnav-group')]
  const items = [...container.querySelectorAll<HTMLElement>('.subnav-item')]
  expect(headings.length).toBeGreaterThan(0)
  expect(items.length).toBeGreaterThan(0)
  const h = type(headings[0]!)
  for (const item of items) {
    const it = type(item)
    expect(h.size).toBeGreaterThan(it.size)
    expect(h.weight).toBeGreaterThanOrEqual(it.weight)
  }
  expect(h).toEqual({ size: 16, weight: 600 })
})

it('a heading reads as a heading: it takes its own line above its items', () => {
  const { container } = render(
    <div className="seal-app seal seal-light app">
      <SubNav active="agents" />
    </div>,
  )
  const heading = container.querySelector<HTMLElement>('.subnav-group')!
  const next = heading.nextElementSibling as HTMLElement
  expect(next.classList.contains('subnav-item')).toBe(true)
  expect(heading.getBoundingClientRect().bottom).toBeLessThanOrEqual(next.getBoundingClientRect().top + 1)
})
