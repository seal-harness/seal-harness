import { render, screen } from '@testing-library/react'
import type { DecisionRow as Row } from '../../core/transcript/messages'
import { DecisionRow } from './DecisionRow'

// Today at 14:21: a decision from today shows only the time.
const today = new Date()
const at = new Date(today.getFullYear(), today.getMonth(), today.getDate(), 14, 21).toISOString()
const approval: Row = {
  kind: 'decision', key: '9-approval', entry: '9', at, streaming: false,
  outcome: 'Allowed once', ok: true, question: null, answer: null, tool: 'SHELL_EXEC', input: 'git push origin fix/utf8-writer',
}

it('an approval says what was decided, when, and for which tool', () => {
  render(<DecisionRow row={approval} />)
  const row = screen.getByRole('article', { name: 'Approval: Allowed once' })
  expect(row).toHaveTextContent(/^Allowed onceat 14:21SHELL_EXECgit push origin fix\/utf8-writer$/)
  expect(screen.getByRole('img', { name: 'Done' })).toBeInTheDocument()
})

it('a rejection is marked as not done', () => {
  render(<DecisionRow row={{ ...approval, outcome: 'Rejected', ok: false }} />)
  expect(screen.getByRole('img', { name: 'Not done' })).toBeInTheDocument()
})

it('a question and its answer are plain text, never markup', () => {
  render(<DecisionRow row={{ ...approval, tool: null, input: '', outcome: 'Answered', question: '<b>Ship?</b>', answer: '**yes**' }} />)
  const row = screen.getByRole('article', { name: 'Question: Answered' })
  expect(row).toHaveTextContent('<b>Ship?</b>')
  expect(row).toHaveTextContent('**yes**')
  expect(row.querySelector('b, strong:not(.strong)')).toBeNull()
})
