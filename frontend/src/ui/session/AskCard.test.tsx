import { render, screen } from '@testing-library/react'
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
  render(<AskCard ask={ask()} agent="seal-coder" />)
  const card = screen.getByRole('region', { name: 'Question' })
  expect(card).toHaveTextContent('seal-coder is waiting for your answer')
  expect(card).toHaveTextContent('Update the pull request description?')
  expect(screen.getByRole('button', { name: 'Yes, update it' })).toHaveClass('btn-primary')
  expect(screen.getByRole('button', { name: 'No, leave it' })).not.toHaveClass('btn-primary')
})

it('an approval says it is waiting and offers nothing that could decide it', () => {
  const { container } = render(<AskCard ask={ask({ answerable: false, options: [], question: 'Run rm -rf build?' })} agent="seal-coder" />)
  expect(container).toHaveTextContent('An approval is waiting. Decide it in the current app.')
  expect(container).not.toHaveTextContent('rm -rf')
  expect(container.querySelector('button, input, textarea, select, a')).toBeNull()
})
