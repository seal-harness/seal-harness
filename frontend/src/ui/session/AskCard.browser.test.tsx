/**
 * The question card's fold, measured rather than asserted by class name.
 *
 * The point of the control is vertical space: the card sits in the dock, outside
 * the part of the page that scrolls, so every pixel it takes is a pixel the
 * transcript does not have. Rendered outside a `.seal` wrapper, `seal.css`'s
 * rules (the header's padding, the body's gaps) do not apply and a body that
 * never shrank would still measure smaller than an empty one. Hence the wrapper,
 * as `buttons.browser.test.tsx` does, and the real stylesheet.
 */
import '../../styles/fonts.css'
import '../../styles/seal.css'
import '../../styles/app.css'
import { afterEach, expect, it } from 'vitest'
import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import type { OpenAsk } from '../../core/sessions/asks'
import { AskCard } from '../../ui/session/AskCard'

afterEach(cleanup)

const LONG = 'The pull request body still describes the first draft. Should I rewrite it to cover the two-plane split and the host-key pinning work, or leave it and open a follow-up issue for the documentation pass?'

const ask = (over: Partial<OpenAsk> = {}): OpenAsk => ({
  id: 'q1',
  question: LONG,
  options: [{ label: 'Rewrite it now' }, { label: 'Leave it and open an issue' }, { label: 'Only fix the heading' }],
  approval: null,
  state: { phase: 'idle' },
  ...over,
})

const approval: OpenAsk = {
  id: 'g1',
  question: 'Allow SHELL_EXEC {"command":"rm -rf build"}? [y/N] ',
  options: [],
  approval: { tool: 'SHELL_EXEC', input: JSON.stringify({ command: 'rm -rf build' }, null, 2) },
  state: { phase: 'idle' },
}

const mount = (a: OpenAsk, name = 'Question details') => {
  const r = render(
    <div className="seal-app seal seal-light">
      <div className="dock">
        <AskCard ask={a} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} onCancel={() => {}} />
      </div>
    </div>,
  )
  const card = r.container.querySelector('.ask') as HTMLElement
  const head = card.querySelector('.ask-head') as HTMLElement
  return { card, head, control: screen.getByRole('button', { name }) }
}

const height = (el: Element) => el.getBoundingClientRect().height

it('folding a long question gives the transcript back most of the height the card took', () => {
  const { card, head, control } = mount(ask())
  const wasOpen = height(card)
  expect(wasOpen).toBeGreaterThan(300)
  fireEvent.click(control)
  const folded = height(card)
  // Folded is the header and nothing else but the card's own hairline frame.
  const frame = getComputedStyle(card)
  expect(folded).toBeCloseTo(height(head) + parseFloat(frame.borderTopWidth) + parseFloat(frame.borderBottomWidth), 0)
  // And that is a real saving on a 900 px screen, not a rounding difference.
  expect(wasOpen - folded).toBeGreaterThan(200)
})

it('the folded header stays one line: the summary is clipped, not wrapped', () => {
  const { head, control } = mount(ask())
  const oneLine = height(head)
  fireEvent.click(control)
  expect(height(head)).toBeCloseTo(oneLine, 0)
})

it('the header is the same height folded and open, so nothing jumps when it is pressed', () => {
  const { head, control } = mount(ask())
  const open = height(head)
  fireEvent.click(control)
  expect(height(head)).toBeCloseTo(open, 0)
})

it('the fold control is a target a person can hit, not a stray glyph', () => {
  const { control } = mount(ask())
  const box = control.getBoundingClientRect()
  // The app's own 32 px control size for a secondary action (`seal.css`, .icon-btn).
  expect(box.width).toBe(32)
  expect(box.height).toBe(32)
})

it('an approval folds to its header too, and its input stops taking room', () => {
  const { card, head, control } = mount(approval, 'Approval details')
  const wasOpen = height(card)
  const input = screen.getByLabelText('Input').getBoundingClientRect().height
  expect(input).toBeGreaterThan(0)
  fireEvent.click(control)
  const frame = getComputedStyle(card)
  expect(height(card)).toBeCloseTo(height(head) + parseFloat(frame.borderTopWidth) + parseFloat(frame.borderBottomWidth), 0)
  // What the input and the decision buttons took is the transcript's again.
  expect(wasOpen - height(card)).toBeGreaterThan(input)
})

it('the rendered / raw switch is a target a person can hit, and the formatted question keeps the card the same width', () => {
  const markdown = 'Which **colour** should the badge be?\n\n- blue\n- green\n- `#1B6CB0`'
  const { card, head } = mount(ask({ question: markdown, options: [] }))
  const rendered = screen.getByRole('button', { name: 'Rendered' })
  const raw = screen.getByRole('button', { name: 'Raw' })
  // The app's own 32 px secondary control (`seal.css`, .chip), in the card's header.
  expect(head).toContainElement(rendered)
  expect(rendered.getBoundingClientRect().height).toBe(32)
  expect(raw.getBoundingClientRect().height).toBe(32)
  // Beside the fold control, not in a column of their own: one line, the same height as the header with no switch.
  expect(rendered.getBoundingClientRect().top).toBeCloseTo(head.querySelector('button[aria-expanded]')!.getBoundingClientRect().top, 0)
  expect(rendered.getBoundingClientRect().right).toBeLessThanOrEqual(head.querySelector('button[aria-expanded]')!.getBoundingClientRect().left)
  // Formatted, the question is the transcript's reading style, inside the card's width.
  const para = card.querySelector('p.msg-body') as HTMLElement
  expect(getComputedStyle(para).fontSize).toBe('16px')
  expect(card.getBoundingClientRect().width).toBeLessThanOrEqual(720)
  expect(card.scrollWidth).toBeLessThanOrEqual(card.clientWidth)
  // Raw: the markers are text, and a long line wraps inside the card rather than running out of it.
  fireEvent.click(raw)
  const shown = card.querySelector('.t-body') as HTMLElement
  expect(shown.textContent).toBe(markdown)
  expect(card.scrollWidth).toBeLessThanOrEqual(card.clientWidth)
})
