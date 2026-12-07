import { fireEvent, render, screen, within } from '@testing-library/react'
import type { DecisionRow as Row } from '../../core/transcript/messages'
import { DecisionRow } from './DecisionRow'

// Today at 14:21: a decision from today shows only the time.
const today = new Date()
const at = new Date(today.getFullYear(), today.getMonth(), today.getDate(), 14, 21).toISOString()
const approval: Row = {
  kind: 'decision', key: '9-approval', entry: '9', at, streaming: false,
  outcome: 'Allowed once', ok: true, question: null, preview: null, answer: null,
  tool: 'SHELL_EXEC', input: 'git push origin fix/utf8-writer',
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

it('an answered question is closed with a one-line preview of it, and the answer beside it', () => {
  render(<DecisionRow row={{ ...approval, tool: null, input: '', outcome: 'Answered', question: '**Ship it?**', preview: 'Ship it?', answer: 'Yes' }} />)
  const row = screen.getByRole('article', { name: 'Question: Answered' })
  const control = within(row).getByRole('button', { name: /Ship it\?/ })
  expect(control).toHaveAttribute('aria-expanded', 'false')
  expect(control).toHaveTextContent('Ship it?')
  // Closed, the question itself is not drawn: only its preview, and it is never raw markup.
  expect(row).not.toHaveTextContent('**Ship it?**')
  expect(row.querySelector('.msg-body')).toBeNull()
  // The answer stays out of the disclosure: it is what the row is about.
  expect(row).toHaveTextContent('Yes')
})

it('an answered question opens to the question in full, markup drawn and raw HTML kept as text', () => {
  render(<DecisionRow row={{ ...approval, tool: null, input: '', outcome: 'Answered', question: '**Ship it?**\n\n- `make check` is green\n- <b>not bold</b>', preview: 'Ship it? make check is green <b>not bold</b>', answer: 'Yes' }} open onToggle={() => {}} />)
  const row = screen.getByRole('article', { name: 'Question: Answered' })
  expect(within(row).getByRole('button', { name: /Ship it\?/ })).toHaveAttribute('aria-expanded', 'true')
  // The opened disclosure's own box, not the row: the question is drawn inside it as markdown.
  const body = within(row).getByRole('button', { name: /Ship it\?/ }).nextElementSibling
  expect(body).not.toBeNull()
  expect(body!.querySelector('strong.strong')).toHaveTextContent('Ship it?')
  expect(body!.querySelector('code.code')).toHaveTextContent('make check')
  expect(body!.querySelectorAll('li')).toHaveLength(2)
  // Raw HTML never becomes an element.
  expect(body!.querySelector('b')).toBeNull()
  expect(body).toHaveTextContent('<b>not bold</b>')
})

it('the disclosure asks to be opened and closed, rather than deciding for itself', () => {
  const asked: boolean[] = []
  const { rerender } = render(<DecisionRow row={{ ...approval, tool: null, input: '', outcome: 'Answered', question: 'Ship it?', preview: 'Ship it?', answer: 'Yes' }} open={false} onToggle={(n) => asked.push(n)} />)
  fireEvent.click(within(screen.getByRole('article', { name: 'Question: Answered' })).getByRole('button', { name: /Ship it\?/ }))
  rerender(<DecisionRow row={{ ...approval, tool: null, input: '', outcome: 'Answered', question: 'Ship it?', preview: 'Ship it?', answer: 'Yes' }} open onToggle={(n) => asked.push(n)} />)
  fireEvent.click(within(screen.getByRole('article', { name: 'Question: Answered' })).getByRole('button', { name: /Ship it\?/ }))
  expect(asked).toEqual([true, false])
})

it('an answered question with no text has nothing to open', () => {
  render(<DecisionRow row={{ ...approval, tool: null, input: '', outcome: 'Not answered', question: null, preview: null, answer: null }} />)
  const row = screen.getByRole('article', { name: 'Question: Not answered' })
  expect(row.querySelector('button')).toBeNull()
  expect(row.querySelector('.msg-body')).toBeNull()
})

it('a decided approval is never a disclosure', () => {
  render(<DecisionRow row={{ ...approval, answer: null }} open onToggle={() => {}} />)
  expect(screen.getByRole('article', { name: 'Approval: Allowed once' }).querySelector('button[aria-expanded]')).toBeNull()
})
