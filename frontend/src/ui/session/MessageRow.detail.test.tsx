import { fireEvent, render, screen } from '@testing-library/react'
import type { MessageRow as Row } from '../../core/transcript/messages'
import { MessageRow } from './MessageRow'

const reply = (over: Partial<Row> = {}): Row => ({
  kind: 'message', key: 'm1', entry: 'e1', from: 'agent', sender: 'seal-coder',
  at: '2026-11-30T14:02:00Z', model: 'llama3.2', tokens: 18400, split: { in: 18000, out: 400 },
  text: 'Fixed it.', streaming: false, thinking: ['Then the parser settles'], ...over,
})

const thinking = () => screen.getByRole('button', { name: /Thinking/ })

describe('one reply at each position', () => {
  it('keeps thinking closed at the first two positions and opens it at the third', () => {
    const { rerender } = render(<MessageRow row={reply()} agent="seal-coder" detail={1} thought={[false]} onToggleThought={() => {}} />)
    expect(thinking().getAttribute('aria-expanded')).toBe('false')
    rerender(<MessageRow row={reply()} agent="seal-coder" detail={3} thought={[true]} onToggleThought={() => {}} />)
    expect(thinking().getAttribute('aria-expanded')).toBe('true')
  })

  it('shows model and tokens only at the third position, but keeps the row tools everywhere', () => {
    for (const detail of [1, 2]) {
      const { container, unmount } = render(<MessageRow row={reply()} agent="seal-coder" detail={detail} thought={[false]} onToggleThought={() => {}} />)
      expect(container.textContent).not.toContain('llama3.2')
      expect(container.textContent).not.toContain('18.4k tokens')
      // Forking must stay reachable: the tools live in the same line as the metadata.
      expect(container.querySelector('[aria-label="Message from seal-coder"]')).not.toBeNull()
      unmount()
    }
    const { container } = render(<MessageRow row={reply()} agent="seal-coder" detail={3} thought={[false]} onToggleThought={() => {}} />)
    expect(container.textContent).toContain('llama3.2')
    expect(container.textContent).toContain('18.4k tokens')
  })

  it('shows the time on the turn\'s first row at the first two positions, and on every row at the third', () => {
    const { container, rerender } = render(<MessageRow row={reply()} agent="seal-coder" detail={1} header={false} thought={[false]} onToggleThought={() => {}} />)
    expect(container.querySelector('time')).toBeNull()
    rerender(<MessageRow row={reply()} agent="seal-coder" detail={1} header thought={[false]} onToggleThought={() => {}} />)
    expect(container.querySelector('time')).not.toBeNull()
    rerender(<MessageRow row={reply()} agent="seal-coder" detail={3} header={false} thought={[false]} onToggleThought={() => {}} />)
    expect(container.querySelector('time')).not.toBeNull()
  })

  it('opens a thinking block at the first position without the level moving', () => {
    // Done-when 6 names a thinking block's own toggle. The component asks; it never
    // decides, so the level cannot move as a side effect of pressing it.
    const asked: number[] = []
    render(<MessageRow row={reply()} agent="seal-coder" detail={1} thought={[false]} onToggleThought={(i) => asked.push(i)} />)
    fireEvent.click(thinking())
    expect(asked).toEqual([0])
    expect(thinking().getAttribute('aria-expanded')).toBe('false')
  })

  it('closes a thinking block at the third position when its own control is used', () => {
    const asked: number[] = []
    render(<MessageRow row={reply()} agent="seal-coder" detail={3} thought={[true]} onToggleThought={(i) => asked.push(i)} />)
    fireEvent.click(thinking())
    expect(asked).toEqual([0])
  })

  it('keys a thinking block by its row and position, so an override cannot leak onto another row', () => {
    // Two rows, each with one block: ids must differ, or opening one would open the other.
    const a = render(<MessageRow row={reply({ key: 'row-a' })} agent="x" detail={3} thought={[true]} onToggleThought={() => {}} />)
    const firstId = a.container.querySelector('button')!.getAttribute('aria-controls')
    a.unmount()
    const b = render(<MessageRow row={reply({ key: 'row-b' })} agent="x" detail={3} thought={[true]} onToggleThought={() => {}} />)
    const secondId = b.container.querySelector('button')!.getAttribute('aria-controls')
    expect(firstId).not.toBe(secondId)
  })

  it('renders a day break above the row, never inside the metadata line', () => {
    const { container } = render(<MessageRow row={reply({ dayChange: '2026-12-01' })} agent="seal-coder" detail={3} thought={[false]} onToggleThought={() => {}} />)
    const article = container.querySelector('article')!
    const first = article.firstElementChild as HTMLElement
    // The break is the row's first child and is not `.msg-meta`, which is baseline-aligned
    // and would push the row tools out of place.
    expect(first.getAttribute('role')).toBe('separator')
    expect(first.className).not.toContain('msg-meta')
    expect(article.querySelector('.msg-meta')!.contains(first)).toBe(false)
  })
})
