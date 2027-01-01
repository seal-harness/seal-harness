import { fireEvent, render, screen, within } from '@testing-library/react'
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

const MD = 'Which **colour** should the badge be?\n\n- blue\n- green'

it('shows the question formatted, with a switch to the text as written and back', () => {
  render(<AskCard ask={ask({ question: MD, options: [] })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  // Formatted to begin with: the emphasis and the list are elements, not asterisks and dashes.
  expect(card.querySelector('p.msg-body strong.strong')).toHaveTextContent('colour')
  expect(card.querySelectorAll('ul.msg-body > li')).toHaveLength(2)
  expect(card).not.toHaveTextContent('**colour**')
  const rendered = screen.getByRole('button', { name: 'Rendered' })
  const raw = screen.getByRole('button', { name: 'Raw' })
  expect(rendered).toHaveAttribute('aria-pressed', 'true')
  expect(raw).toHaveAttribute('aria-pressed', 'false')

  fireEvent.click(raw)
  expect(raw).toHaveAttribute('aria-pressed', 'true')
  expect(rendered).toHaveAttribute('aria-pressed', 'false')
  // As written: the markers are there, and nothing was turned into a list.
  expect(card).toHaveTextContent('**colour**')
  expect(card.querySelector('p.msg-body, ul, li, strong')).toBeNull()
  // Its own line breaks are kept, and nothing runs past the card.
  const shown = card.querySelector('.t-body')!
  expect(shown.textContent).toBe(MD)
  expect(shown).toHaveStyle({ whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' })

  fireEvent.click(rendered)
  expect(card.querySelector('p.msg-body strong.strong')).toHaveTextContent('colour')
  expect(card).not.toHaveTextContent('**colour**')
})

it('the switch names what it changes, which of the two is showing, and lives in the header', () => {
  render(<AskCard ask={ask({ question: MD, options: [] })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  const head = card.querySelector('.ask-head')!
  const group = screen.getByRole('group', { name: 'Show the question as' })
  // In the header, where a person looks for the card's own controls — not a row of its
  // own at the top of the body, where it cost the question a line the dock cannot spare.
  expect(head).toContainElement(group)
  expect(card.querySelector('.card-pad')).not.toContainElement(group)
  // Both ways of reading the question are a real button, so either is one press away by keyboard or touch.
  expect(within(group).getByRole('button', { name: 'Rendered' })).toHaveAttribute('aria-pressed', 'true')
  expect(within(group).getByRole('button', { name: 'Raw' })).toHaveAttribute('aria-pressed', 'false')
})

it('a one-line plain question formats to itself, so the card offers no switch to flip', () => {
  render(<AskCard ask={ask()} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  expect(card).toHaveTextContent('Update the pull request description?')
  expect(within(card).queryByRole('group', { name: 'Show the question as' })).toBeNull()
  expect(within(card).queryByRole('button', { name: 'Raw' })).toBeNull()
})

it('a folded card puts the switch away with the text, and remembers the choice it was left in', () => {
  render(<AskCard ask={ask({ question: MD, options: [] })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  fireEvent.click(screen.getByRole('button', { name: 'Raw' }))
  fireEvent.click(fold(card, 'Question details'))
  expect(within(card).queryByRole('group', { name: 'Show the question as' })).toBeNull()
  fireEvent.click(fold(card, 'Question details'))
  expect(screen.getByRole('button', { name: 'Raw' })).toHaveAttribute('aria-pressed', 'true')
  expect(card).toHaveTextContent('**colour**')
})

it('a question no longer open shows its text, and no switch to flip', () => {
  render(<AskCard ask={ask({ question: MD, state: { phase: 'closed' } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  expect(card).toHaveTextContent('This question is no longer open')
  expect(within(card).queryByRole('group', { name: 'Show the question as' })).toBeNull()
})

/** The control in a card's header; its name stays the same while the description flips. */
const fold = (card: HTMLElement, name: string) => within(card).getByRole('button', { name })
const described = (button: HTMLElement) => document.getElementById(button.getAttribute('aria-describedby')!)!

it('shows the question and one button per choice', () => {
  render(<AskCard ask={ask()} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  expect(card).toHaveTextContent('seal-coder is waiting for your answer')
  expect(card).toHaveTextContent('Update the pull request description?')
  // No choice looks chosen or recommended.
  expect(screen.getByRole('button', { name: 'Yes, update it' })).not.toHaveClass('btn-primary')
  expect(screen.getByRole('button', { name: 'Yes, update it' }).className).toBe(screen.getByRole('button', { name: 'No, leave it' }).className)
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
  // And no switch over its input: that is JSON, shown as the gateway sent it.
  expect(within(card).queryByRole('group', { name: 'Show the question as' })).toBeNull()
})

it('an approval of a tool that handles secrets says its input is not shown', () => {
  render(<AskCard ask={approval({ approval: { tool: 'SECRET_MANAGE', input: null } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  expect(screen.queryByLabelText('Input')).toBeNull()
  expect(screen.getByRole('region', { name: 'Approval' })).toHaveTextContent('Its input is not shown.')
})

it('while a decision is sent no second one can start; a failed one says the approval is still open', () => {
  const { rerender } = render(<AskCard ask={approval({ state: { phase: 'sending', answer: 'once' } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  // Every decision, and only the decisions: folding the card away while one is on its
  // way is exactly when there is room to read the transcript.
  for (const name of ['Allow once', 'Allow for this session', 'Always allow', 'Reject']) expect(screen.getByRole('button', { name })).toBeDisabled()
  expect(fold(screen.getByRole('region', { name: 'Approval' }), 'Approval details')).toBeEnabled()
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

it('the header folds the question away, leaving room to read the transcript, and back again', () => {
  render(<AskCard ask={ask()} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  const head = card.querySelector('.ask-head')!
  // In the header, where a person looks for it, and not in the body.
  expect(head).toContainElement(fold(card, 'Question details'))
  expect(fold(card, 'Question details').getAttribute('aria-expanded')).toBe('true')
  expect(within(card).getByRole('textbox', { name: 'Or write your own answer' })).toBeTruthy()
  expect(head).not.toHaveTextContent('Update the pull request description?')

  fireEvent.click(fold(card, 'Question details'))
  expect(fold(card, 'Question details').getAttribute('aria-expanded')).toBe('false')
  // Nothing left to answer with, and nothing taking room below the header.
  expect(within(card).queryByRole('textbox')).toBeNull()
  expect(within(card).queryByRole('button', { name: 'Yes, update it' })).toBeNull()
  expect(within(card).queryByRole('button', { name: 'Send answer' })).toBeNull()
  expect(within(card).queryByRole('button', { name: 'Cancel the question' })).toBeNull()
  // Folded, the header still says who waits, and what for.
  expect(head).toHaveTextContent('seal-coder is waiting for your answer')
  expect(head).toHaveTextContent('Update the pull request description?')

  fireEvent.click(fold(card, 'Question details'))
  expect(fold(card, 'Question details').getAttribute('aria-expanded')).toBe('true')
  expect(within(card).getByRole('button', { name: 'Yes, update it' })).toBeTruthy()
})

it('the fold control says what pressing it does, in a description that flips with the state', () => {
  render(<AskCard ask={ask()} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  // The name is short and stable — it is announced on every press — and the action lives in
  // the description. A real element, not `display:none`, so assistive technology can reach it.
  expect(described(fold(card, 'Question details'))).toHaveTextContent('Collapse the question to read the transcript.')
  fireEvent.click(fold(card, 'Question details'))
  expect(described(fold(card, 'Question details'))).toHaveTextContent('Expand the question to answer it.')
})

it('an approval folds the same way, and the folded header still names the tool that waits', () => {
  render(<AskCard ask={approval()} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Approval' })
  const head = card.querySelector('.ask-head')!
  const control = fold(card, 'Approval details')
  expect(control.getAttribute('aria-expanded')).toBe('true')
  expect(within(card).getByRole('button', { name: 'Allow once' })).toBeTruthy()

  fireEvent.click(control)
  expect(within(card).queryByRole('button', { name: 'Allow once' })).toBeNull()
  expect(within(card).queryByLabelText('Input')).toBeNull()
  expect(head).toHaveTextContent('seal-coder is waiting for your approval')
  expect(head).toHaveTextContent('Run SHELL_EXEC?')
})

it('a folded card is not cancelled by Esc: the cancellation it stands for is out of sight', () => {
  let cancelled = 0
  render(<AskCard ask={ask()} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} onCancel={() => cancelled++} />)
  const card = screen.getByRole('region', { name: 'Question' })
  fireEvent.click(fold(card, 'Question details'))
  fireEvent.keyDown(fold(card, 'Question details'), { key: 'Escape' })
  expect(cancelled).toBe(0)
  fireEvent.click(fold(card, 'Question details'))
  fireEvent.keyDown(screen.getByRole('textbox'), { key: 'Escape' })
  expect(cancelled).toBe(1)
})

it('a folded card stays folded while the answer is sent, and opens to say the question closed', () => {
  const { rerender } = render(<AskCard ask={ask()} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  fireEvent.click(fold(card, 'Question details'))
  rerender(<AskCard ask={ask({ state: { phase: 'sending', answer: 'Yes, update it' } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  expect(fold(card, 'Question details').getAttribute('aria-expanded')).toBe('false')
  // Answered elsewhere (another tab, the server): a folded card must not stay folded on a
  // question that no longer waits, or the person is left looking at a card that says nothing
  // and wondering whether they still owe an answer. Closed, there is nothing left to fold.
  rerender(<AskCard ask={ask({ state: { phase: 'closed' } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  expect(within(card).getByRole('status')).toHaveTextContent('This question is no longer open')
  expect(within(card).queryByRole('button')).toBeNull()
})

it('a folded card opens itself when the answer fails, so the failure is not hidden with the body', () => {
  const { rerender } = render(<AskCard ask={ask()} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  const card = screen.getByRole('region', { name: 'Question' })
  fireEvent.click(fold(card, 'Question details'))
  // Still folded while the answer is on its way: there is nothing to read yet.
  rerender(<AskCard ask={ask({ state: { phase: 'sending', answer: 'Yes, update it' } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  expect(within(card).queryByRole('status')).toBeNull()
  // Failed: the card comes back open, because a failure the person cannot see is a failure
  // they answer twice or not at all. The control stays, so they can fold it again after.
  rerender(<AskCard ask={ask({ state: { phase: 'failed', message: 'The gateway did not answer.' } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  expect(within(card).getByRole('status')).toHaveTextContent('The gateway did not answer. The question is still open.')
  expect(fold(card, 'Question details').getAttribute('aria-expanded')).toBe('true')
  // And "may not have arrived" is the same news, so it opens too.
  fireEvent.click(fold(card, 'Question details'))
  rerender(<AskCard ask={ask({ state: { phase: 'unknown', message: 'No reply.' } })} agent="seal-coder" onAnswer={() => {}} onDecide={() => {}} />)
  expect(within(card).getByRole('status')).toBeInTheDocument()
})
