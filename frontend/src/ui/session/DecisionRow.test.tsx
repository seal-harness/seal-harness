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
const asked: Row = {
  kind: 'decision', key: '10-ask', entry: '10', at, streaming: false,
  outcome: 'Answered', ok: true, tool: null, input: '',
  question: 'Which colour should the button be?', answer: 'Blue, and keep the label short.',
}
const LONG = 'Blue.\n\nAnd then a second paragraph that would take several lines to read on its own.'

/** The answer as one element, by its exact text, whatever whitespace the DOM normalises. */
const answerText = (text: string) =>
  screen.getByText((_, el) => el?.tagName === 'SPAN' && el.textContent === text)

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
  render(<DecisionRow row={{ ...asked, question: '<b>Ship?</b>', answer: '**yes**' }} detail={3} />)
  const row = screen.getByRole('article', { name: 'Question: Answered' })
  expect(row).toHaveTextContent('<b>Ship?</b>')
  expect(row).toHaveTextContent('**yes**')
  expect(row.querySelector('b, strong:not(.strong)')).toBeNull()
})

/**
 * An answer came from the person, not from Seal, so it stands on the right — the
 * same side the person's own messages stand on — and at the positions that show
 * less it is one line: enough to see what was answered without the answer taking
 * the row the question is on.
 */
describe('the answer stands on the right, and previews at the lower positions', () => {
  it('puts the answer at the right edge, under the question', () => {
    render(<DecisionRow row={asked} detail={3} />)
    const group = screen.getByRole('group', { name: 'Your answer' })
    // On the side the reader's own messages stand on.
    expect(group.className).toContain('is-mine')
    // Below the question, which stays where it was, on the left.
    const question = screen.getByText('Which colour should the button be?')
    expect(question.compareDocumentPosition(group) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  })

  it('shows the whole answer at the last position', () => {
    render(<DecisionRow row={{ ...asked, answer: LONG }} detail={3} />)
    const text = answerText(LONG)
    // Not clipped to one line, and nothing to hover for: it is all there.
    expect(text.className).not.toContain('clip')
    expect(text.getAttribute('title')).toBeNull()
  })

  it.each([1, 2])('shows one line of the answer at position %i', (detail) => {
    render(<DecisionRow row={{ ...asked, answer: LONG }} detail={detail} />)
    const text = answerText(LONG)
    // One line: the clip class is the ellipsis. The text stays whole in the page, so a
    // screen reader and the browser's own find still see all of it.
    expect(text.className).toContain('clip')
    // And the whole of it on hover, for a reader who can see only the first line.
    expect(text.getAttribute('title')).toBe(LONG)
    // The first line is what stays visible: enough to tell one answer from another.
    expect(text.textContent!.startsWith('Blue.')).toBe(true)
  })

  it('says what happened, and no answer, when the question closed without one', () => {
    render(<DecisionRow row={{ ...asked, outcome: 'Not answered', ok: false, answer: null }} detail={1} />)
    const group = screen.getByRole('group', { name: 'Your answer' })
    expect(group.textContent).toContain('Not answered')
    expect(group.textContent).not.toContain('Blue')
  })

  it('leaves an approval exactly as it was: no answer, no right-hand block', () => {
    render(<DecisionRow row={approval} detail={1} />)
    expect(screen.getByRole('article', { name: 'Approval: Allowed once' }).querySelector('.is-mine')).toBeNull()
  })
})
