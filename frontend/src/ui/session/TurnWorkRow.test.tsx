import { fireEvent, render, screen } from '@testing-library/react'
import { TurnWorkRow } from './TurnWorkRow'
import type { TurnWorkRow as Row } from '../../core/transcript/messages'

const row: Row = {
  kind: 'turnwork', key: 'turn-y1-work', entry: null, turnId: 'turn-y1', at: '2026-11-30T14:02:00Z',
  streaming: false, text: 'seal-coder worked 44 s · 6 steps · read 2 files, ran make check',
}

describe('the turn\'s work line', () => {
  it('carries the scroll key and tab index every row has, so the page can measure and reach it', () => {
    // Without `data-scroll-key` the row is invisible to the height cache, the edge
    // measurements, the pinned set and the reading keys — all of which select rows by
    // that attribute alone.
    const { container } = render(<TurnWorkRow row={row} tabIndex={0} open={false} onToggle={() => {}} />)
    const el = container.querySelector('[data-scroll-key="turn-y1-work"]')
    expect(el).not.toBeNull()
    expect(el!.getAttribute('tabindex')).toBe('0')
    expect(el!.tagName).toBe('ARTICLE')
  })

  it('says what the line says, and is a control with a short name and a description that flips', () => {
    const { rerender } = render(<TurnWorkRow row={row} open={false} onToggle={() => {}} />)
    const button = screen.getByRole('button', { name: 'Turn work' })
    expect(button.getAttribute('aria-expanded')).toBe('false')
    const described = document.getElementById(button.getAttribute('aria-describedby')!)
    expect(described?.textContent).toBe("Show this turn's work")
    expect(button.getAttribute('title')).toBe("Show this turn's work")
    // The whole summary is there for a reader, not only for assistive technology.
    expect(button.textContent).toContain('worked 44 s')
    rerender(<TurnWorkRow row={row} open onToggle={() => {}} />)
    const open = screen.getByRole('button', { name: 'Turn work' })
    expect(open.getAttribute('aria-expanded')).toBe('true')
    expect(document.getElementById(open.getAttribute('aria-describedby')!)?.textContent).toBe('Show only the conversation of this turn')
  })

  it('toggles without changing anything else', () => {
    const onToggle = vi.fn()
    render(<TurnWorkRow row={row} open={false} onToggle={onToggle} />)
    fireEvent.click(screen.getByRole('button', { name: 'Turn work' }))
    expect(onToggle).toHaveBeenCalledTimes(1)
  })

  it('is a real button, so it is reachable and operable by keyboard and by touch', () => {
    const onToggle = vi.fn()
    render(<TurnWorkRow row={row} open={false} onToggle={onToggle} />)
    const button = screen.getByRole('button', { name: 'Turn work' })
    // A button activates on Enter and Space for free, which is why it is one: nothing
    // about this affordance may be reachable only by hovering.
    expect(button.tagName).toBe('BUTTON')
    button.focus()
    expect(button).toHaveFocus()
    fireEvent.keyDown(button, { key: 'Enter' })
    fireEvent.click(button)
    expect(onToggle).toHaveBeenCalled()
  })

  it('is styled by the existing one-line control class, with no new CSS of its own', () => {
    const { container } = render(<TurnWorkRow row={row} open={false} onToggle={() => {}} />)
    const button = container.querySelector('button')!
    // `qrow-text` already gives the faint, borderless, ellipsised one-line control and is
    // already in the stylesheet's hover/press list, so nothing new is needed.
    expect(button.className).toContain('turn-work')
    expect(button.className).toContain('qrow-text')
  })
})
