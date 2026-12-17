import { afterEach, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import { SessionMarkMenu } from './SessionMarkMenu'

afterEach(() => cleanup())

const show = (props: Partial<Parameters<typeof SessionMarkMenu>[0]> = {}) => {
  const onChoose = vi.fn()
  render(<SessionMarkMenu title="Session a" pending={null} onChoose={onChoose} {...props} />)
  return { onChoose, button: screen.getByRole('button', { name: /Session status/ }) }
}

/** Enter/leave with an explicit pointerType (React derives enter/leave from
 * pointerover/pointerout, and jsdom sets no pointerType on its own). */
const enter = (el: Element, pointerType: string) => fireEvent.pointerEnter(el, { pointerType })
const leave = (el: Element, pointerType: string) => fireEvent.pointerLeave(el, { pointerType })

it('opens on a mouse pointer entering the control, and closes when it leaves', () => {
  const { button } = show()
  expect(screen.queryByRole('group', { name: 'Set session status' })).toBeNull()
  enter(button, 'mouse')
  const panel = screen.getByRole('group', { name: 'Set session status' })
  expect(panel).toBeInTheDocument()
  expect(Array.from(panel.querySelectorAll('button')).map((b) => b.textContent)).toEqual(['On hold', 'Done', 'Abandoned'])
  leave(button, 'mouse')
  expect(screen.queryByRole('group', { name: 'Set session status' })).toBeNull()
})

it('shows the marks it is given: a row already On hold offers Done and Abandoned only', () => {
  const { button } = show({ marks: ['done', 'abandoned'] })
  enter(button, 'mouse')
  const panel = screen.getByRole('group', { name: 'Set session status' })
  expect(Array.from(panel.querySelectorAll('button')).map((b) => b.textContent)).toEqual(['Done', 'Abandoned'])
})

// Plan Gate round 1: the pointer crosses from the control DOWN INTO the panel.
it('stays open while the pointer moves from the control into the panel', () => {
  const { button } = show()
  enter(button, 'mouse')
  const panel = screen.getByRole('group', { name: 'Set session status' })
  // Entering the panel is entering the same wrapper, so leaving the button is
  // not leaving the group.
  enter(panel, 'mouse')
  expect(screen.getByRole('group', { name: 'Set session status' })).toBeInTheDocument()
})

// pointerenter fires before click on a touch screen, so opening on hover would
// open-then-close. A touch enter must do nothing, and the tap must open.
it('a touch pointer-enter does not open it, and a tap does', () => {
  const { button } = show()
  enter(button, 'touch')
  expect(screen.queryByRole('group', { name: 'Set session status' })).toBeNull()
  fireEvent.click(button)
  expect(screen.getByRole('group', { name: 'Set session status' })).toBeInTheDocument()
})

it('a click never closes an already-open panel', () => {
  const { button } = show()
  enter(button, 'mouse')
  expect(screen.getByRole('group', { name: 'Set session status' })).toBeInTheDocument()
  fireEvent.click(button)
  expect(screen.getByRole('group', { name: 'Set session status' })).toBeInTheDocument()
})

it('focus opens it, Tab walks the items, and Escape closes and restores focus', () => {
  const { button } = show()
  fireEvent.focus(button)
  const panel = screen.getByRole('group', { name: 'Set session status' })
  const items = Array.from(panel.querySelectorAll('button'))
  expect(items.map((b) => b.textContent)).toEqual(['On hold', 'Done', 'Abandoned'])
  // Each item is a real tab stop: plain buttons, no roving focus.
  for (const b of items) expect(b).not.toHaveAttribute('tabindex')
  fireEvent.keyDown(items[0]!, { key: 'Escape' })
  expect(screen.queryByRole('group', { name: 'Set session status' })).toBeNull()
  expect(document.activeElement).toBe(button)
})

it('an outside pointerdown closes it', () => {
  const { button } = show()
  fireEvent.focus(button)
  expect(screen.getByRole('group', { name: 'Set session status' })).toBeInTheDocument()
  fireEvent.pointerDown(document.body)
  expect(screen.queryByRole('group', { name: 'Set session status' })).toBeNull()
})

// Done-when 1: "choosing one closes the menu and applies it". A choose keeps
// the pointer inside the panel, so no other close path covers this.
it('choosing an item closes the menu and reports the right word', () => {
  const { onChoose, button } = show()
  enter(button, 'mouse')
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  expect(onChoose).toHaveBeenCalledWith('done')
  expect(screen.queryByRole('group', { name: 'Set session status' })).toBeNull()
})

it('the glyph is a chevron, not a flag', () => {
  const { button } = show()
  // The chevron is a stroked path; a flag would be a filled one.
  expect(button.querySelector('svg path')).not.toBeNull()
  expect(button.querySelector('svg')).toHaveAttribute('fill', 'none')
})

// A disabled focused element drops focus to document.body, so it must be
// aria-disabled with a guarded click, never disabled.
it('while pending the button is aria-disabled (not disabled) and says what it is doing', () => {
  render(<SessionMarkMenu title="Session a" pending="done" onChoose={() => {}} />)
  const button = screen.getByRole('button', { name: 'Moving to Done…' })
  expect(button).toHaveAttribute('aria-disabled', 'true')
  expect(button).not.toBeDisabled()
  fireEvent.click(button)
  expect(screen.queryByRole('group', { name: 'Set session status' })).toBeNull()
})

/** Mounts the control inside a scroller of the given height, with the row at
 * the given offset, so the flip/clamp measurement can be driven by a test. */
function showInScroller(scrollerBottom: number, anchorTop: number, anchorBottom: number) {
  const scroller = document.createElement('div')
  scroller.className = 'rail-scroll'
  scroller.getBoundingClientRect = () => ({ top: 0, bottom: scrollerBottom, left: 0, right: 300, width: 300, height: scrollerBottom, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect
  document.body.appendChild(scroller)
  // Render INSIDE the scroller, so the layout effect measures against it.
  render(
    <SessionMarkMenu title="Session a" pending={null} onChoose={() => {}} />,
    { container: scroller },
  )
  const button = screen.getByRole('button', { name: /Session status/ })
  button.getBoundingClientRect = () => ({ top: anchorTop, bottom: anchorBottom, left: 0, right: 24, width: 24, height: anchorBottom - anchorTop, x: 0, y: anchorTop, toJSON: () => ({}) }) as DOMRect
  // jsdom does no layout, so the panel reports scrollHeight 0; a real panel is
  // ~100 px tall. Stubbed so the flip decision has something to compare.
  Object.defineProperty(HTMLElement.prototype, 'scrollHeight', { configurable: true, get: () => 100 })
  fireEvent.focus(button)
  const panel = screen.getByRole('group', { name: 'Set session status' })
  return { panel, button }
}

it('opens upward when the row is at the bottom of the scroller', () => {
  const { panel } = showInScroller(600, 540, 580)
  expect(panel).toHaveAttribute('data-open-up')
})

it('clamps when neither side has room, rather than being cut off', () => {
  // A short scroller: ~30 px below and above the row.
  const { panel } = showInScroller(60, 10, 30)
  expect(panel.style.maxHeight).not.toBe('')
})
