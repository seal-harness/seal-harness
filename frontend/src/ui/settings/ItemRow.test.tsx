import { fireEvent, render, screen } from '@testing-library/react'
import { ItemRow } from './ItemRow'

/** jsdom lays nothing out, so each test says how wide the text is and how wide its line. */
function size(el: HTMLElement, text: number, line: number) {
  Object.defineProperty(el, 'scrollWidth', { configurable: true, value: text })
  Object.defineProperty(el, 'clientWidth', { configurable: true, value: line })
}

it('a title or second line that is cut off shows in full on hover', () => {
  render(<ItemRow title="a-very-long-agent-name" meta="ollama · qwen3-coder:30b-a3b-instruct-q4_K_M" active={false} onOpen={() => undefined} />)
  const title = screen.getByText('a-very-long-agent-name')
  const meta = screen.getByText(/qwen3-coder/)
  size(title, 300, 120)
  size(meta, 400, 120)
  fireEvent.pointerEnter(title)
  fireEvent.pointerEnter(meta)
  expect(title).toHaveAttribute('title', 'a-very-long-agent-name')
  expect(meta).toHaveAttribute('title', 'ollama · qwen3-coder:30b-a3b-instruct-q4_K_M')
})

it('text that fits has no tooltip', () => {
  render(<ItemRow title="coder" meta="ollama · m1" active={false} onOpen={() => undefined} />)
  const title = screen.getByText('coder')
  size(title, 40, 120)
  fireEvent.pointerEnter(title)
  expect(title).not.toHaveAttribute('title')
})
