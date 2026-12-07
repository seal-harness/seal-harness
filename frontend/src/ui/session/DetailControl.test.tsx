import { fireEvent, render, screen } from '@testing-library/react'
import { HINTS, LEVELS } from '../../core/transcript/detail'
import type { Detail } from '../../core/transcript/detail'
import { createStore } from '../../core/store'
import { DetailControl } from './DetailControl'

/** A level the test drives, standing in for `detailFor(sharedStore)`. */
function fakeDetail(level = 1) {
  const store = createStore({ level, kept: true })
  const chosen: number[] = []
  const detail: Detail = {
    get: store.get,
    subscribe: store.subscribe,
    choose(n) { chosen.push(n); store.set({ level: n, kept: true }) },
  }
  return { detail, chosen }
}

const group = () => screen.getByRole('group', { name: 'Detail, less to more' })

describe('the detail control', () => {
  it('offers one numbered position per level, with the current one pressed', () => {
    const { detail } = fakeDetail(2)
    render(<DetailControl detail={detail} />)
    for (let n = 1; n <= LEVELS; n++) {
      const button = screen.getByRole('button', { name: `${n} of ${LEVELS}` })
      expect(button.getAttribute('aria-pressed')).toBe(n === 2 ? 'true' : 'false')
    }
  })

  it('is a named group, so a reader is told what the row of numbers is', () => {
    const { detail } = fakeDetail()
    render(<DetailControl detail={detail} />)
    expect(group()).toBeTruthy()
  })

  it('chooses a position when one is clicked', () => {
    const { detail, chosen } = fakeDetail(1)
    render(<DetailControl detail={detail} />)
    fireEvent.click(screen.getByRole('button', { name: `3 of ${LEVELS}` }))
    expect(chosen).toEqual([3])
  })

  it('is operable by keyboard and by touch, because each position is a button', () => {
    const { detail, chosen } = fakeDetail(1)
    render(<DetailControl detail={detail} />)
    const third = screen.getByRole('button', { name: `3 of ${LEVELS}` })
    // A real button activates on Enter and Space for free; a slider would need both
    // implemented, and the positions would not be exactly reachable.
    expect(third.tagName).toBe('BUTTON')
    third.focus()
    expect(third).toHaveFocus()
    fireEvent.keyDown(third, { key: 'Enter' })
    fireEvent.click(third)
    expect(chosen).toEqual([3])
  })

  it('says which way is more detail, in words, before and after the numbers', () => {
    const { detail } = fakeDetail()
    const { container } = render(<DetailControl detail={detail} />)
    const text = container.textContent ?? ''
    // The direction survives wrapping and is never carried by shape or colour alone.
    expect(text.indexOf('Less detail')).toBeGreaterThanOrEqual(0)
    expect(text.indexOf('More detail')).toBeGreaterThan(text.indexOf('Less detail'))
    // DOM order, not CSS order: "Less detail" really precedes the numbers and "More
    // detail" really follows them, so the direction survives any wrapping.
    const less = [...group().querySelectorAll('span')].find((s) => s.textContent === 'Less detail')!
    const more = [...group().querySelectorAll('span')].find((s) => s.textContent === 'More detail')!
    const first = screen.getByRole('button', { name: `1 of ${LEVELS}` })
    const last = screen.getByRole('button', { name: `${LEVELS} of ${LEVELS}` })
    expect(less.compareDocumentPosition(first) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    expect(last.compareDocumentPosition(more) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  })

  it('names each position shortly and describes it with that position\'s own hint', () => {
    const { detail } = fakeDetail()
    render(<DetailControl detail={detail} />)
    for (let n = 1; n <= LEVELS; n++) {
      const button = screen.getByRole('button', { name: `${n} of ${LEVELS}` })
      const described = button.getAttribute('aria-describedby')
      expect(described).toBeTruthy()
      const hint = document.getElementById(described!)
      // Its own position's hint, not another's.
      expect(hint?.textContent).toBe(HINTS[n - 1])
    }
  })

  it('offers the same hint on hover, and keeps it off the screen', () => {
    const { detail } = fakeDetail()
    render(<DetailControl detail={detail} />)
    for (let n = 1; n <= LEVELS; n++) {
      const button = screen.getByRole('button', { name: `${n} of ${LEVELS}` })
      expect(button.getAttribute('title')).toBe(HINTS[n - 1])
    }
    // Hidden from sight but not from assistive technology: inline styles, which jsdom can read
    // (no stylesheet is resolved in this environment).
    const hints = screen.getByRole('group', { name: 'Detail, less to more' }).querySelectorAll<HTMLElement>('[data-hint]')
    expect(hints.length).toBe(LEVELS)
    for (const el of hints) {
      expect(el.style.position).toBe('absolute')
      expect(el.style.width).toBe('1px')
      expect(el.style.height).toBe('1px')
      expect(el.style.overflow).toBe('hidden')
      // Not `display:none` or `hidden`, which would remove it from assistive technology.
      expect(el.style.display).not.toBe('none')
      expect(el.hasAttribute('hidden')).toBe(false)
    }
  })

  it('shows the position it is on after the level changes elsewhere', () => {
    const { detail } = fakeDetail(1)
    render(<DetailControl detail={detail} />)
    expect(screen.getByRole('button', { name: `1 of ${LEVELS}` }).getAttribute('aria-pressed')).toBe('true')
    fireEvent.click(screen.getByRole('button', { name: `2 of ${LEVELS}` }))
    expect(screen.getByRole('button', { name: `2 of ${LEVELS}` }).getAttribute('aria-pressed')).toBe('true')
  })
})
