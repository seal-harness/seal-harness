import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import { createStore } from '../../core/store'
import type { MessageRow, StepsRow, TranscriptRow } from '../../core/transcript/messages'
import type { OlderState, TranscriptView } from '../../core/transcript/session'
import { stubMatchMedia } from '../setup/testing'
import { Transcript } from './Transcript'

beforeAll(() => stubMatchMedia())

const msg = (over: Partial<MessageRow> & { key: string }): MessageRow => ({
  kind: 'message', entry: over.key, from: 'agent', sender: 'seal-coder', at: '2026-12-05T08:22:00Z',
  model: null, tokens: null, text: '', streaming: false, ...over,
})

const steps = (key: string): StepsRow => ({
  kind: 'steps', key, sessionId: 's1', entry: key, at: '2026-12-05T08:22:30Z', streaming: false,
  failed: 0, ms: 1200,
  steps: [{
    key: `${key}-c1`, name: 'SHELL_EXEC', input: 'make check', full: '{"command":"make check"}',
    anchor: 'tc-c1', entry: key, result: 'ok', parts: [{ text: 'ok', more: null }], done: true, failed: false,
  }],
})

const preamble = (key: string): TranscriptRow => ({
  kind: 'preamble', key, entry: key, at: '2026-12-05T08:21:00Z', streaming: false,
  title: 'System prompt', summary: 'You are Seal', body: 'You are Seal', mono: false,
})

function mount(rows: readonly TranscriptRow[], density: 'readable' | 'everything', older: OlderState = 'start') {
  const source = Object.assign(
    createStore<TranscriptView>({ phase: 'ready', rows, older, gap: 'none', replaced: new Map() }),
    { retry: () => {}, retryGap: () => {}, loadOlder: () => {} },
  )
  const seen: string[] = []
  render(<Transcript transcript={source} agent="seal-coder" density={density} onChangeDensity={(m) => seen.push(m)} />)
  return seen
}

const turn = [
  preamble('p1'),
  msg({ key: 'you', from: 'you', sender: 'You', text: 'fix the build' }),
  steps('st1'),
  msg({ key: 'reply', text: 'The build is green.' }),
]

it('Readable shows your message and the turn conclusion, and hides the working', () => {
  mount(turn, 'readable')
  expect(screen.getByText('fix the build')).toBeInTheDocument()
  expect(screen.getByText('The build is green.')).toBeInTheDocument()
  expect(screen.queryByRole('article', { name: /step/ })).toBeNull()
  expect(screen.queryByRole('group', { name: 'System prompt' })).toBeNull()
})

it('Everything shows the steps and the preamble, both already open', () => {
  mount(turn, 'everything')
  const list = screen.getByRole('list', { name: 'Steps' })
  expect(list).toBeInTheDocument()
  expect(list).toHaveTextContent('SHELL_EXEC')
  const system = screen.getByRole('group', { name: 'System prompt' })
  expect(system).toHaveTextContent('You are Seal')
})

it('a SECRET_MANAGE step shows no input, no result and no button to reveal them in Everything', () => {
  const secret: StepsRow = {
    ...steps('st2'),
    steps: [{ key: 'st2-c1', name: 'SECRET_MANAGE', input: '', full: '', anchor: 'tc-c2', entry: 'st2', result: null, parts: null, done: true, failed: false }],
  }
  mount([msg({ key: 'you', from: 'you', sender: 'You', text: 'set it' }), secret], 'everything')
  expect(screen.queryByRole('button', { name: /Show input/ })).toBeNull()
  expect(screen.queryByRole('button', { name: /Show result/ })).toBeNull()
  expect(screen.getByRole('list', { name: 'Steps' })).toHaveTextContent('SECRET_MANAGE')
})

it('Readable hides the Thinking control entirely on a reply that has prose', () => {
  mount([msg({ key: 'you', from: 'you', sender: 'You', text: 'go' }), msg({ key: 'r', text: 'done', thinking: ['hmm'] })], 'readable')
  expect(screen.queryByRole('button', { name: 'Thinking' })).toBeNull()
  expect(screen.queryByText('hmm')).toBeNull()
})

it('Readable expands the newest thinking and closes the earlier one, leaving neither empty (A1, A3a)', () => {
  const quiet = (key: string, t: string) => msg({ key, text: '', thinking: [t] })
  mount([msg({ key: 'you', from: 'you', sender: 'You', text: 'go' }), quiet('q1', 'first thought'), quiet('q2', 'second thought')], 'readable')
  expect(screen.getByText('second thought')).toBeInTheDocument()
  expect(screen.queryByText('first thought')).toBeNull()
  // The earlier one still has its own line, so the turn is not a bare timestamp.
  expect(screen.getAllByRole('button', { name: 'Thinking' })).toHaveLength(2)
})

it('Readable with rows but nothing to show says so, and offers the other view', () => {
  // A session whose turns left only preambles and steps: nothing Readable keeps.
  const seen = mount([preamble('p1'), steps('st1')], 'readable')
  expect(screen.getByText('Nothing to read here.')).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Show everything' }))
  expect(seen).toEqual(['everything'])
})

it('a session with no rows at all still says No messages yet', () => {
  mount([], 'readable')
  expect(screen.getByText('No messages yet.')).toBeInTheDocument()
})

it('a permalink to a hidden step shows that one row, opened, without changing the view', () => {
  window.history.replaceState(null, '', '/sessions/s1#tc-c1')
  mount(turn, 'readable')
  const list = screen.getByRole('list', { name: 'Steps' })
  expect(list).toHaveTextContent('SHELL_EXEC')
  window.history.replaceState(null, '', '/sessions/s1')
})

afterEach(() => cleanup())
