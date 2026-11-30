import { fireEvent, render, screen } from '@testing-library/react'
import type { OpenAsk } from '../../core/sessions/asks'
import { AskCard } from './AskCard'

const ask = (over: Partial<OpenAsk> = {}): OpenAsk => ({
  id: 'q1',
  question: 'Update the pull request description?',
  options: [{ label: 'Yes, update it' }, { label: 'No, leave it' }],
  answerable: true,
  state: { phase: 'idle' },
  ...over,
})

it('shows the question and one button per choice', () => {
  render(<AskCard ask={ask()} agent="seal-coder" sessionId="s1" onAnswer={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  expect(card).toHaveTextContent('seal-coder is waiting for your answer')
  expect(card).toHaveTextContent('Update the pull request description?')
  // No choice looks chosen or recommended.
  expect(screen.getByRole('button', { name: 'Yes, update it' })).not.toHaveClass('btn-primary')
  expect(screen.getByRole('button', { name: 'Yes, update it' }).className).toBe(screen.getByRole('button', { name: 'No, leave it' }).className)
})

it('an approval says it is waiting, links to the session in the current app, and offers nothing that could decide it', () => {
  const { container } = render(<AskCard ask={ask({ answerable: false, options: [], question: 'Run rm -rf build?' })} agent="seal-coder" sessionId="s1" onAnswer={() => {}} />)
  expect(container).toHaveTextContent('An approval is waiting. Decide it in the current app.')
  expect(container).not.toHaveTextContent('rm -rf')
  expect(screen.getByRole('link', { name: 'Decide it in the current app' })).toHaveAttribute('href', '/session/s1?ui=old')
  expect(container.querySelector('button, input, textarea, select')).toBeNull()
})

it('a choice answers with its label; while sending, no second answer can start', () => {
  const answers: string[] = []
  const { rerender } = render(<AskCard ask={ask()} agent="seal-coder" sessionId="s1" onAnswer={(t) => answers.push(t)} />)
  fireEvent.click(screen.getByRole('button', { name: 'No, leave it' }))
  expect(answers).toEqual(['No, leave it'])
  rerender(<AskCard ask={ask({ state: { phase: 'sending', answer: 'No, leave it' } })} agent="seal-coder" sessionId="s1" onAnswer={(t) => answers.push(t)} />)
  expect(screen.getByRole('button', { name: 'Yes, update it' })).toBeDisabled()
  expect(screen.getByRole('button', { name: /No, leave it/ })).toBeDisabled()
})

it('a question the server no longer had says so, without a failure or buttons', () => {
  render(<AskCard ask={ask({ state: { phase: 'closed' } })} agent="seal-coder" sessionId="s1" onAnswer={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  expect(card).toHaveTextContent('This question is no longer open')
  expect(card).not.toHaveTextContent(/fail|error/i)
  expect(card.querySelector('button')).toBeNull()
})

it('the card has its own answer field; Send answer sends what was typed there', () => {
  const answers: string[] = []
  render(<AskCard ask={ask()} agent="seal-coder" sessionId="s1" onAnswer={(t) => answers.push(t)} />)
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
  render(<AskCard ask={ask({ options: [] })} agent="seal-coder" sessionId="s1" onAnswer={(t) => answers.push(t)} />)
  const field = screen.getByRole('textbox', { name: 'Your answer' })
  fireEvent.change(field, { target: { value: 'staging' } })
  fireEvent.keyDown(field, { key: 'Enter' })
  expect(answers).toEqual(['staging'])
})
