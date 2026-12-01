import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { render, screen, fireEvent, act } from '@testing-library/react'
import {
  StatusMenu,
  HOVER_OPEN_DWELL_MS,
  HOVER_CLOSE_DELAY_MS,
} from '../StatusMenu'

/** Advance past a timer and flush the resulting React update. */
function tick(ms: number) {
  act(() => {
    vi.advanceTimersByTime(ms)
  })
}

function renderMenu(
  props: Partial<React.ComponentProps<typeof StatusMenu>> = {},
) {
  const onSetStatus = vi.fn()
  render(
    <StatusMenu
      current="recent"
      onSetStatus={onSetStatus}
      label="Test session"
      testId="status-menu"
      {...props}
    />,
  )
  return { onSetStatus, trigger: screen.getByTestId('status-menu') }
}

describe('StatusMenu', () => {
  beforeEach(() => {
    vi.useFakeTimers()
  })
  afterEach(() => {
    vi.useRealTimers()
  })

  it('offers the five settable statuses, in order, and never Recent', () => {
    // `recent` is the default "no decision yet" value, not a choice: Recent
    // Sessions is the union of finished + canceled (+ undecided), so a menu
    // item for it would have nothing to mean.
    const { trigger } = renderMenu()
    fireEvent.click(trigger)
    const items = screen.getAllByRole('option')
    expect(items.map((i) => i.textContent)).toEqual([
      'Backlog',
      'Icebox',
      'Finished',
      'Canceled',
      'Archived',
    ])
    expect(items.map((i) => i.textContent)).not.toContain('Recent')
  })

  it('renders five options', () => {
    const { trigger } = renderMenu()
    fireEvent.click(trigger)
    expect(screen.getAllByRole('option')).toHaveLength(5)
  })

  it('marks the current status as selected', () => {
    const { trigger } = renderMenu({ current: 'backlog' })
    fireEvent.click(trigger)
    const selected = screen
      .getAllByRole('option')
      .filter((i) => i.getAttribute('aria-selected') === 'true')
    expect(selected).toHaveLength(1)
    expect(selected[0]!.textContent).toBe('Backlog')
  })

  it('selects nothing when the status is unknown (older server)', () => {
    // A row must not claim a fact the server never stated.
    const { trigger } = renderMenu({ current: undefined })
    fireEvent.click(trigger)
    const selected = screen
      .getAllByRole('option')
      .filter((i) => i.getAttribute('aria-selected') === 'true')
    expect(selected).toHaveLength(0)
  })

  it('fires onSetStatus with the chosen status and closes', () => {
    const { onSetStatus, trigger } = renderMenu()
    fireEvent.click(trigger)
    fireEvent.click(screen.getByText('Backlog'))
    expect(onSetStatus).toHaveBeenCalledWith('backlog')
    expect(screen.queryAllByRole('option')).toHaveLength(0)
  })

  // ── hover-to-open (the operator's preferred interaction) ──────────────

  it('opens on hover after the dwell, without a click', () => {
    const { trigger } = renderMenu()
    fireEvent.mouseEnter(trigger)
    expect(screen.queryAllByRole('option')).toHaveLength(0)
    tick(HOVER_OPEN_DWELL_MS)
    expect(screen.getAllByRole('option')).toHaveLength(5)
  })

  it('does not open if the pointer leaves before the dwell elapses', () => {
    // Sweeping the cursor across the sidebar while scanning must not flash a
    // menu on every row it crosses.
    const { trigger } = renderMenu()
    fireEvent.mouseEnter(trigger)
    tick(HOVER_OPEN_DWELL_MS - 10)
    fireEvent.mouseLeave(trigger)
    tick(HOVER_OPEN_DWELL_MS + 10)
    expect(screen.queryAllByRole('option')).toHaveLength(0)
  })

  it('survives a brief pointer exit so the pointer can travel to the menu', () => {
    // Moving diagonally from trigger to item exits the trigger first; the
    // close delay is the travel budget.
    const { trigger } = renderMenu()
    fireEvent.mouseEnter(trigger)
    tick(HOVER_OPEN_DWELL_MS)
    fireEvent.mouseLeave(trigger)
    tick(HOVER_CLOSE_DELAY_MS - 20)
    expect(screen.getAllByRole('option')).toHaveLength(5)
  })

  it('closes after the pointer stays away past the close delay', () => {
    const { trigger } = renderMenu()
    fireEvent.mouseEnter(trigger)
    tick(HOVER_OPEN_DWELL_MS)
    fireEvent.mouseLeave(trigger)
    tick(HOVER_CLOSE_DELAY_MS + 10)
    expect(screen.queryAllByRole('option')).toHaveLength(0)
  })

  it('stays open while the pointer is over the menu itself', () => {
    const { trigger } = renderMenu()
    fireEvent.mouseEnter(trigger)
    tick(HOVER_OPEN_DWELL_MS)
    fireEvent.mouseLeave(trigger)
    const list = screen.getByRole('listbox')
    fireEvent.mouseEnter(list)
    tick(HOVER_CLOSE_DELAY_MS + 50)
    expect(screen.getAllByRole('option')).toHaveLength(5)
  })

  // ── keyboard reachability (constraint: no unclosable tab) ─────────────

  it('is in the tab order — not display:none or visibility:hidden', () => {
    // The regression guard for the class this control replaced: `.session-archive`
    // is display:none until hover, which removes it from the tab order, so a
    // keyboard user could never reach the only close affordance on a session tab.
    const { trigger } = renderMenu()
    const style = window.getComputedStyle(trigger)
    expect(style.display).not.toBe('none')
    expect(style.visibility).not.toBe('hidden')
    expect(trigger.tagName).toBe('BUTTON')
  })

  it('exposes the menu ARIA contract on the trigger', () => {
    const { trigger } = renderMenu()
    expect(trigger.getAttribute('aria-haspopup')).toBe('listbox')
    expect(trigger.getAttribute('aria-expanded')).toBe('false')
    fireEvent.click(trigger)
    expect(trigger.getAttribute('aria-expanded')).toBe('true')
  })

  it('opens on Enter (keyboard)', () => {
    const { trigger } = renderMenu()
    fireEvent.keyDown(trigger, { key: 'Enter' })
    expect(screen.getAllByRole('option')).toHaveLength(5)
  })

  it('opens on Space (keyboard)', () => {
    const { trigger } = renderMenu()
    fireEvent.keyDown(trigger, { key: ' ' })
    expect(screen.getAllByRole('option')).toHaveLength(5)
  })

  it('closes on Escape and returns focus to the trigger', () => {
    const { trigger } = renderMenu()
    fireEvent.click(trigger)
    fireEvent.keyDown(trigger, { key: 'Escape' })
    expect(screen.queryAllByRole('option')).toHaveLength(0)
    expect(document.activeElement).toBe(trigger)
  })

  it('closes on an outside mousedown without selecting', () => {
    const { onSetStatus, trigger } = renderMenu()
    fireEvent.click(trigger)
    fireEvent.mouseDown(document.body)
    expect(screen.queryAllByRole('option')).toHaveLength(0)
    expect(onSetStatus).not.toHaveBeenCalled()
  })

  it('closes on scroll rather than pointing at a moved row', () => {
    const { trigger } = renderMenu()
    fireEvent.click(trigger)
    fireEvent.scroll(window)
    expect(screen.queryAllByRole('option')).toHaveLength(0)
  })
})
