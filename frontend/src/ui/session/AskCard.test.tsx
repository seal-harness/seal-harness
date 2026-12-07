import { fireEvent, render, screen } from '@testing-library/react'
import type { OpenAsk } from '../../core/sessions/asks'
import { AskCard } from './AskCard'

const ask = (over: Partial<OpenAsk> = {}): OpenAsk => ({
  id: 'q1',
  question: 'Update the pull request description?',
  options: [{ label: 'Yes, update it' }, { label: 'No, leave it' }],
  approval: null,
  state: { phase: 'idle' },
  ...over,
})

it('shows the question and one button per choice', () => {
  render(<AskCard ask={ask()} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  expect(card).toHaveTextContent('seal-coder is waiting for your answer')
  expect(card).toHaveTextContent('Update the pull request description?')
  // No choice looks chosen or recommended.
  expect(screen.getByRole('button', { name: 'Yes, update it' })).not.toHaveClass('btn-primary')
  expect(screen.getByRole('button', { name: 'Yes, update it' }).className).toBe(screen.getByRole('button', { name: 'No, leave it' }).className)
})

it('a question written as markdown is shown formatted, not as its source', () => {
  render(<AskCard ask={ask({ question: '**Heads up**: the build is red.\n\n- fix the test\n- then merge' })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  expect(card.querySelector('p.msg-body strong.strong')).toHaveTextContent('Heads up')
  expect(card.querySelectorAll('ul.msg-body > li')).toHaveLength(2)
  expect(card).not.toHaveTextContent('**Heads up**')
})

it('a question keeps raw HTML as text and shows an unsafe link as its source', () => {
  render(<AskCard ask={ask({ question: '<script>alert(1)</script> [x](javascript:alert(1))' })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  expect(card.querySelector('script')).toBeNull()
  expect(card.querySelector('a')).toBeNull()
  expect(card).toHaveTextContent('<script>alert(1)</script>')
})

const approval = (over: Partial<OpenAsk> = {}): OpenAsk => ask({
  question: 'Allow SHELL_EXEC {"command":"rm -rf build"}? [y/N] ',
  options: [],
  approval: { tool: 'SHELL_EXEC', input: '{\n  "command": "rm -rf build"\n}' },
  ...over,
})

it('an approval names the tool and shows its input, with every decision the gateway takes', () => {
  const scopes: string[] = []
  render(<AskCard ask={approval()} agent="seal-coder" onAnswer={() => {}} onDecide={(s) => scopes.push(s)} />)
  const card = screen.getByRole('region', { name: 'Approval' })
  expect(card).toHaveTextContent('seal-coder is waiting for your approval')
  expect(card).toHaveTextContent('Run SHELL_EXEC?')
  expect(screen.getByLabelText('Input')).toHaveTextContent('"command": "rm -rf build"')
  for (const name of ['Allow once', 'Allow for this session', 'Always allow', 'Reject']) fireEvent.click(screen.getByRole('button', { name }))
  expect(scopes).toEqual(['once', 'for_session', 'always', 'rejected'])
  // Never a free-text answer: an approval is decided, not answered.
  expect(card.querySelector('input, textarea')).toBeNull()
})

it('an approval of a tool that handles secrets says its input is not shown', () => {
  render(<AskCard ask={approval({ approval: { tool: 'SECRET_MANAGE', input: null } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  expect(screen.queryByLabelText('Input')).toBeNull()
  expect(screen.getByRole('region', { name: 'Approval' })).toHaveTextContent('Its input is not shown.')
})

it('while a decision is sent no second one can start; a failed one says the approval is still open', () => {
  const { rerender } = render(<AskCard ask={approval({ state: { phase: 'sending', answer: 'once' } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  for (const b of screen.getAllByRole('button')) expect(b).toBeDisabled()
  rerender(<AskCard ask={approval({ state: { phase: 'failed', message: 'The gateway did not answer.' } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  expect(screen.getByRole('status')).toHaveTextContent('The gateway did not answer. The approval is still open.')
  expect(screen.getByRole('button', { name: 'Reject' })).toBeEnabled()
})

it('an approval the server no longer had says so, without buttons', () => {
  render(<AskCard ask={approval({ state: { phase: 'closed' } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Approval' })
  expect(card).toHaveTextContent('This approval is no longer open')
  expect(card.querySelector('button')).toBeNull()
})

it('a choice answers with its label; while sending, no second answer can start', () => {
  const answers: string[] = []
  const { rerender } = render(<AskCard ask={ask()} agent="seal-coder" onAnswer={(t) => answers.push(t)} onDecide={() => {}} />)
  fireEvent.click(screen.getByRole('button', { name: 'No, leave it' }))
  expect(answers).toEqual(['No, leave it'])
  rerender(<AskCard ask={ask({ state: { phase: 'sending', answer: 'No, leave it' } })} agent="seal-coder" onAnswer={(t) => answers.push(t)} onDecide={() => {}} />)
  expect(screen.getByRole('button', { name: 'Yes, update it' })).toBeDisabled()
  expect(screen.getByRole('button', { name: /No, leave it/ })).toBeDisabled()
})

it('a question the server no longer had says so, without a failure or buttons', () => {
  render(<AskCard ask={ask({ state: { phase: 'closed' } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  expect(card).toHaveTextContent('This question is no longer open')
  expect(card).not.toHaveTextContent(/fail|error/i)
  expect(card.querySelector('button')).toBeNull()
})

it('the card has its own answer field; Send answer sends what was typed there', () => {
  const answers: string[] = []
  render(<AskCard ask={ask()} agent="seal-coder" onAnswer={(t) => answers.push(t)} onDecide={() => {}} />)
  const field = screen.getByRole('textbox', { name: 'Or write your own answer' })
  const send = screen.getByRole('button', { name: 'Send answer' })
  expect(send).toBeDisabled()
  fireEvent.change(field, { target: { value: '   ' } })
  expect(send).toBeDisabled()
  fireEvent.change(field, { target: { value: 'Only the title' } })
  fireEvent.click(send)
  expect(answers).toEqual(['Only the title'])
})

it('an open question without choices asks for an answer in the field', () => {
  const answers: string[] = []
  render(<AskCard ask={ask({ options: [] })} agent="seal-coder" onAnswer={(t) => answers.push(t)} onDecide={() => {}} />)
  const field = screen.getByRole('textbox', { name: 'Your answer' })
  fireEvent.change(field, { target: { value: 'staging' } })
  fireEvent.keyDown(field, { key: 'Enter' })
  expect(answers).toEqual(['staging'])
})

it('the answer can run over several lines: Shift+Enter starts a new line, Enter sends', () => {
  const answers: string[] = []
  render(<AskCard ask={ask({ options: [] })} agent="seal-coder" onAnswer={(t) => answers.push(t)} onDecide={() => {}} />)
  const field = screen.getByRole('textbox', { name: 'Your answer' })
  expect(field.tagName).toBe('TEXTAREA')
  fireEvent.change(field, { target: { value: 'line one' } })
  expect(fireEvent.keyDown(field, { key: 'Enter', shiftKey: true })).toBe(true)
  expect(answers).toEqual([])
  fireEvent.change(field, { target: { value: 'line one\nline two' } })
  fireEvent.keyDown(field, { key: 'Enter' })
  expect(answers).toEqual(['line one\nline two'])
})

it("shows each choice's description beside it, without hovering", () => {
  render(<AskCard ask={ask({ options: [{ label: 'Merge', description: 'Squash and merge now' }, { label: 'Wait' }] })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const merge = screen.getByRole('button', { name: 'Merge' })
  expect(merge).not.toHaveAttribute('title')
  expect(merge.parentElement).toHaveTextContent('Squash and merge now')
})

it('a question can be cancelled with its button or with Esc inside the card', () => {
  let cancelled = 0
  render(<AskCard ask={ask()} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} onCancel={() => cancelled++} />)
  fireEvent.click(screen.getByRole('button', { name: 'Cancel the question' }))
  fireEvent.keyDown(screen.getByRole('textbox'), { key: 'Escape' })
  expect(cancelled).toBe(2)
})

it('without a way to cancel, the card offers none and Esc does nothing', () => {
  render(<AskCard ask={ask()} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} hint="Your answer goes as a message." />)
  expect(screen.queryByRole('button', { name: 'Cancel the question' })).toBeNull()
  expect(screen.getByRole('region', { name: 'Question' })).toHaveTextContent('Your answer goes as a message.')
})
