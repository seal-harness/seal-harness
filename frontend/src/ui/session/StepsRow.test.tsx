import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import type { StepsRow as Row } from '../../core/transcript/steps'
import { PreambleRow } from './PreambleRow'
import { StepsRow } from './StepsRow'
import type { PreambleRow as Preamble } from '../../core/transcript/messages'

const row: Row = {
  kind: 'steps', key: 'st', sessionId: 's1', entry: 'st', at: '2026-12-05T08:22:00Z', streaming: false, failed: 0, ms: 1200,
  steps: [{
    key: 'st-c1', name: 'SHELL_EXEC', input: 'make check', full: '{"command":"make check"}',
    anchor: 'tc-c1', entry: 'st', result: 'ok', parts: [{ text: 'ok', more: null }], done: true, failed: false,
  }],
}

const preamble: Preamble = {
  kind: 'preamble', key: 'p', entry: 'p', at: '2026-12-05T08:21:00Z', streaming: false,
  title: 'System prompt', summary: 'One line of the prompt', body: 'The whole prompt.', mono: false,
}

afterEach(() => cleanup())

it('a steps row starts closed by default, as every existing caller expects', () => {
  render(<StepsRow row={row} />)
  expect(screen.queryByRole('list', { name: 'Steps' })).toBeNull()
})

it('openDefault starts it open, which is what Everything asks for', () => {
  render(<StepsRow row={row} openDefault />)
  expect(screen.getByRole('list', { name: 'Steps' })).toHaveTextContent('SHELL_EXEC')
})

it("a reader's own close is honoured after a re-render, so the view does not fight them", () => {
  const { rerender } = render(<StepsRow row={row} openDefault />)
  fireEvent.click(screen.getByRole('button', { name: /1 step/ }))
  expect(screen.queryByRole('list', { name: 'Steps' })).toBeNull()
  rerender(<StepsRow row={row} openDefault />)
  expect(screen.queryByRole('list', { name: 'Steps' })).toBeNull()
})

it('a target still opens the row even when openDefault is false (a link wins)', () => {
  render(<StepsRow row={row} target="st-c1" />)
  expect(screen.getByRole('list', { name: 'Steps' })).toBeInTheDocument()
})

it('a preamble starts closed by default, as every existing caller expects', () => {
  render(<PreambleRow row={preamble} />)
  expect(screen.queryByText('The whole prompt.')).toBeNull()
})

it('openDefault mounts it open, which is what Everything asks for', () => {
  // A fresh mount: `Disclosure` keeps its own state and only ever opens from
  // outside, so changing the prop on a mounted row is not what the view does —
  // Readable unmounts preambles and Everything mounts them.
  render(<PreambleRow row={preamble} openDefault />)
  expect(screen.getByText('The whole prompt.')).toBeInTheDocument()
})
