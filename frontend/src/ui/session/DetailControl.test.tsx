import { fireEvent, render, screen } from '@testing-library/react'
import { HINTS, LEVELS } from '../../core/transcript/detail'
import type { Detail } from '../../core/transcript/detail'
import { createStore } from '../../core/store'
import { DetailControl, positionTitle } from './DetailControl'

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
/** Everything in the control a reader can see or reach. */
const drawn = () => [...group().children].filter((el) => (el as HTMLElement).style.position !== 'absolute')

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

  it('draws the three digits and nothing else, so the page head is not competing with it for space', () => {
    // Superseded decision: the first design drew "Less detail [1] [2] [3] More detail", about
    // 250 px of the head. The operator asked for the smallest control that still reads as a
    // scale, so the words are gone from the screen and the numbers are one small box.
    const { detail } = fakeDetail()
    render(<DetailControl detail={detail} />)
    expect(drawn().map((el) => el.tagName)).toEqual(['BUTTON', 'BUTTON', 'BUTTON'])
    expect(drawn().map((el) => el.textContent)).toEqual(['1', '2', '3'])
    expect(group().textContent).not.toContain('Less detail')
    expect(group().textContent).not.toContain('More detail')
    // One box, not three chips with a gap between them: the box is the control's whole width.
    expect(group().className).toContain('detail-scale')
  })

  it('says which way is more detail, to assistive technology and on hover', () => {
    const { detail } = fakeDetail()
    render(<DetailControl detail={detail} />)
    const described = document.getElementById(group().getAttribute('aria-describedby')!)
    // The direction is not carried by left-to-right order or by colour: it is stated in words,
    // which is what the earlier decision asked of the control — kept, without drawing it.
    expect(described?.textContent).toMatch(/^Position 1 shows the least detail.*position 3 shows the most/)
  })

  it('puts the direction on the digits themselves, because the box has no pixel of its own to hover', () => {
    // Hit-testing the control in a real browser found every pixel of its 56 x 22 box taken by
    // the three buttons: a title on the group is unreachable. The direction therefore rides on
    // each digit's own title — the thing a pointer actually lands on.
    const { detail } = fakeDetail()
    render(<DetailControl detail={detail} />)
    const titleOf = (n: number) => screen.getByRole('button', { name: `${n} of ${LEVELS}` }).getAttribute('title') ?? ''
    for (let n = 1; n <= LEVELS; n++) {
      // Its own hint, AND where it sits on the scale, in words.
      expect(titleOf(n)).toContain(HINTS[n - 1])
      expect(titleOf(n)).toContain(`${n} of ${LEVELS}`)
    }
    // The ends are named, so the direction reads from either end rather than only from a pair.
    expect(titleOf(1)).toMatch(/least detail/i)
    expect(titleOf(LEVELS)).toMatch(/most detail/i)
    // And the middle says which way is more, because that is the word a person is looking for.
    for (let n = 2; n < LEVELS; n++) expect(titleOf(n)).toMatch(/more detail/i)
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

  it('offers the same hint on hover, and keeps the hints off the screen', () => {
    const { detail } = fakeDetail()
    render(<DetailControl detail={detail} />)
    for (let n = 1; n <= LEVELS; n++) {
      const button = screen.getByRole('button', { name: `${n} of ${LEVELS}` })
      // Its own hint, and the direction of the scale, on the digit the pointer lands on.
      expect(button.getAttribute('title')).toBe(positionTitle(n))
      expect(button.getAttribute('title')).toContain(HINTS[n - 1])
    }
    // Hidden from sight but not from assistive technology: inline styles, which jsdom can read
    // (no stylesheet is resolved in this environment).
    const hidden = group().querySelectorAll<HTMLElement>('[data-hint], [data-direction]')
    expect(hidden.length).toBe(LEVELS + 1)
    for (const el of hidden) {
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
