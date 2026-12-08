import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import { vi } from 'vitest'
import { PortsProvider } from '../bind/core'
import { portsAnswering } from '../setup/testing'

/** The row inside the ports a real page gives it (the copy button needs a clock). */
const withPorts = (ui: React.ReactNode) => {
  const s = portsAnswering(() => null)
  return render(<PortsProvider ports={s.ports}>{ui}</PortsProvider>)
}
import type { MessageRow as Row } from '../../core/transcript/messages'
import { MessageRow } from './MessageRow'
import { ForkContext } from './RowTools'

const at = new Date(2026, 11, 1, 14, 6).toISOString()
const reply: Row = {
  kind: 'message', key: '1', entry: '1', from: 'agent', sender: null, at, model: 'gemma4:31b', tokens: null,
  text: 'The five new tests fail as expected. Next I', streaming: false,
}
// A web message: the generic sender, so the row stands as the reader's own.
const yours: Row = { ...reply, from: 'you', sender: 'You', genericSender: true, model: null, text: 'Are the tests green?' }

it('a stopped reply keeps its text and says it was stopped, and when', () => {
  render(<MessageRow row={{ ...reply, stopped: true }} agent="seal-coder" />)
  const row = screen.getByRole('article', { name: 'Message from seal-coder' })
  expect(row).toHaveTextContent('The five new tests fail as expected. Next I')
  expect(row).toHaveTextContent("Stopped at 14:06The reply is incomplete. Work already done isn't undone.")
})

it('a finished reply says nothing about stopping', () => {
  render(<MessageRow row={reply} agent="seal-coder" />)
  expect(screen.getByRole('article')).not.toHaveTextContent(/stopped/i)
})

const branch = (ui: React.ReactNode) =>
  render(<ForkContext.Provider value={(at) => ({ page: 'fork', id: 's1', at })}>{ui}</ForkContext.Provider>)

it.each([
  ['a reply', reply],
  ['your message', yours],
])('%s offers "Branch session from here" with the branch icon, a link to the fork draft at its point', (_, row) => {
  window.history.replaceState(null, '', '/sessions/s1')
  branch(<MessageRow row={{ ...row, forkAt: 4 }} agent="seal-coder" />)
  const link = screen.getByRole('link', { name: 'Branch session from here' })
  expect(link).toHaveAttribute('title', 'Branch session from here')
  expect(link).toHaveAttribute('href', '/sessions/s1/fork/4')
  expect(link.querySelector('svg[data-icon="branch"]')).not.toBeNull()
  expect(link).not.toHaveTextContent(/\S/)
  fireEvent.click(link)
  expect(window.location.pathname).toBe('/sessions/s1/fork/4')
})

it('offers no branch where a fork cannot start, or when Seal cannot fork', () => {
  branch(<MessageRow row={reply} agent="seal-coder" />)
  expect(screen.queryByRole('link', { name: /Branch/ })).toBeNull()
  cleanup()
  render(<MessageRow row={{ ...reply, forkAt: 4 }} agent="seal-coder" />)
  expect(screen.queryByRole('link', { name: /Branch/ })).toBeNull()
})

it('thinking is closed under a Thinking button and opens to its text', () => {
  const thought = 'First I check the tests.\nThen the parser.'
  render(<MessageRow row={{ ...reply, thinking: [thought] }} agent="seal-coder" />)
  expect(screen.queryByText(/Then the parser/)).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: /^Thinking\s*First I check the tests\./ }))
  expect(screen.getByText(/Then the parser/)).toBeInTheDocument()
})

it('closed, a thinking box previews the first line of what was thought', () => {
  const thought = 'Let me read the composer before changing it.\n\nIt handles Enter in a keydown handler.'
  render(<MessageRow row={{ ...reply, thinking: [thought] }} agent="seal-coder" />)
  const toggle = screen.getByRole('button', { name: /^Thinking/ })
  expect(toggle).toHaveTextContent('Let me read the composer before changing it. \u2026')
  expect(toggle).not.toHaveTextContent('It handles Enter')
})

it('a message from an earlier day shows its date, not only the time', () => {
  render(<MessageRow row={{ ...reply, at: new Date(2026, 0, 2, 9, 5).toISOString() }} agent="seal-coder" />)
  expect(screen.getByRole('article')).toHaveTextContent('2026-01-02 09:05')
})

it('a note from Seal is one small line, with no fork', () => {
  const note: Row = { kind: 'message', key: 'm-model', entry: 'm', from: 'seal', sender: 'Seal', at, model: null, tokens: null, text: 'Model changed to fake:latest (ollama)', note: true, streaming: false }
  branch(<MessageRow row={note} agent="seal-coder" />)
  const row = screen.getByRole('article', { name: 'Model changed to fake:latest (ollama)' })
  expect(row).toHaveTextContent('Model changed to fake:latest (ollama)')
  expect(screen.queryByRole('link', { name: /Branch/ })).toBeNull()
})

it('your message is marked as yours, so the transcript can put it on the right', () => {
  render(<MessageRow row={yours} agent="seal-coder" />)
  expect(screen.getByRole('article', { name: 'Message from You' })).toHaveClass('msg', 'is-you')
})

// A message another session sent with SESSION_SEND: it must not wear the
// operator's right edge, and it must say which session wrote it.
it('another session\u2019s message sits at the left, not on the operator\u2019s right edge', () => {
  withPorts(<MessageRow row={{ ...reply, from: 'session', sender: 'Session 20261208-145743-609-86ff', text: 'hello from A', origin: { id: '20261208-145743-609-86ff', title: null, agent: null } }} agent="seal-coder" />)
  const row = screen.getByRole('article')
  expect(row).toHaveClass('msg', 'is-session')
  expect(row).not.toHaveClass('is-you')
  expect(row).toHaveTextContent('Session 20261208-145743-609-86ff')
})

it('heads a message from another session with a name a person can use, not the id', () => {
  // `sender` carries the id (the lists may arrive after the row was built); the heading
  // is derived from the resolved origin, so the name wins.
  withPorts(<MessageRow row={{ ...reply, from: 'session', sender: 'Session 20261208-145743-609-86ff', text: 'hi', origin: { id: '20261208-145743-609-86ff', title: 'Migrating the parser', agent: 'seal-coder' } }} agent="seal-coder" />)
  const row = screen.getByRole('article')
  // The name is the heading and a link to the sending session.
  const link = screen.getByRole('link', { name: 'Migrating the parser' })
  expect(row).toHaveAccessibleName('Message from another session, Migrating the parser')
  expect(link).toHaveAttribute('href', '/sessions/20261208-145743-609-86ff')
  // The id is a tooltip, not the heading, and one click away to copy.
  expect(link).toHaveAttribute('title', 'Migrating the parser (session 20261208-145743-609-86ff)')
  expect(row).not.toHaveTextContent('20261208-145743-609-86ff')
  expect(screen.getByRole('button', { name: 'Copy the sending session id, 20261208-145743-609-86ff' })).toBeInTheDocument()
})

it('copies the sending session id from the small button', async () => {
  const writeText = vi.fn(() => Promise.resolve())
  Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } })
  withPorts(<MessageRow row={{ ...reply, from: 'session', sender: 'seal-coder', text: 'hi', origin: { id: '20261208-145743-609-86ff', title: null, agent: 'seal-coder' } }} agent="seal-coder" />)
  fireEvent.click(screen.getByRole('button', { name: /Copy the sending session id/ }))
  expect(writeText).toHaveBeenCalledWith('20261208-145743-609-86ff')
  expect(await screen.findByRole('button', { name: 'Session id copied' })).toBeInTheDocument()
})

it('says a message came from another session, and which one, to a screen reader', () => {
  withPorts(<MessageRow row={{ ...reply, from: 'session', sender: 'Session 20261208-145743-609-86ff', text: 'hi', origin: { id: '20261208-145743-609-86ff', title: null, agent: null } }} agent="seal-coder" />)
  expect(screen.getByRole('article')).toHaveAccessibleName('Message from another session, Session 20261208-145743-609-86ff')
})

it.each([
  ['a reply', reply],
  ['a note from Seal', { kind: 'message' as const, key: 'm-model', entry: 'm', from: 'seal' as const, sender: 'Seal', at, model: null, tokens: null, text: 'Model changed', note: true as const, streaming: false }],
])('%s is not marked as yours: it stays on the left', (_, row) => {
  render(<MessageRow row={row} agent="seal-coder" />)
  expect(screen.getByRole('article')).not.toHaveClass('is-you')
})

/**
 * A message of yours is not labelled: who wrote it is plain from where it
 * stands, and a "You" row above it cost a whole line of the transcript. What
 * was on that line — when it was written, and the three tools — ends the
 * message instead, right-justified after the text.
 */
describe('your own message: no label row, its facts at the end of the text', () => {
  it('says "You" nowhere on the row, and spends no line on it', () => {
    render(<MessageRow row={yours} agent="seal-coder" detail={3} />)
    const article = screen.getByRole('article', { name: 'Message from You' })
    expect(article.textContent).not.toContain('You')
    // One line of facts, and it is below the text rather than above it.
    const foot = article.querySelector('.msg-foot')
    expect(foot).not.toBeNull()
    expect(article.querySelector('.msg-meta')).toBeNull()
  })

  it('puts the time first and then the three tools, at the right end of that line', () => {
    render(
      <ForkContext.Provider value={(at) => ({ page: 'fork', id: 's1', at })}>
        <MessageRow row={{ ...yours, forkAt: 4 }} agent="seal-coder" detail={3} />
      </ForkContext.Provider>,
    )
    const article = screen.getByRole('article', { name: 'Message from You' })
    const foot = article.querySelector('.msg-foot')!
    // After the text, not before it.
    const text = [...article.querySelectorAll('p')].find((p) => p.textContent === 'Are the tests green?')!
    expect(text.compareDocumentPosition(foot) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    // The time first, then the tools, and nothing else on the line.
    const drawn = [...foot.children].filter((c) => !(c as HTMLElement).classList.contains('clip'))
    expect(drawn[0]!.tagName).toBe('TIME')
    // The tools are the same three the metadata line carried: here, Seal can fork but not
    // copy a link, so the one it offers is the branch link. The order is what matters.
    expect(screen.getAllByRole('link', { name: 'Branch session from here' })).toHaveLength(1)
    expect(drawn[1]!.contains(screen.getByRole('link', { name: 'Branch session from here' }))).toBe(true)
    expect(drawn).toHaveLength(2)
    // Right-justified: the line's own class ends it at the right edge (jsdom has no layout,
    // so where it actually lands is measured in MessageRow.browser.test.tsx).
    expect(foot.className).toContain('msg-foot')
  })

  it('shows its time at every position, because it always opens a turn', () => {
    // Not "at the turn's first row at the first two positions": a message of the reader's is
    // always a turn's opening row, so it always wears the time. It also keeps this row the
    // same height at every position, which is what stops a level change moving it.
    for (const detail of [1, 2, 3]) {
      for (const header of [false, true]) {
        const { container, unmount } = render(<MessageRow row={yours} agent="seal-coder" detail={detail} header={header} />)
        expect(container.querySelector('time'), `detail ${detail}, header ${header}`).not.toBeNull()
        unmount()
      }
    }
  })

  it('keeps the name of a person who wrote over a chat channel, because the name is the news', () => {
    // In a group chat the sender is real information: only the generic "You" goes.
    render(<MessageRow row={{ ...yours, sender: 'zoe', genericSender: false }} agent="seal-coder" detail={3} />)
    const article = screen.getByRole('article', { name: 'Message from zoe' })
    expect(article.textContent).toContain('zoe')
    // And it keeps the line above the text, as any agent row does.
    expect(article.firstElementChild!.className).toContain('msg-meta')
  })

  it('keys "mine" off a fact, not off the sender\'s display text', () => {
    // A person on a chat channel may genuinely be called "You". Comparing the display name to
    // the string 'You' would then render their message as the reader's own and drop their name
    // — attribution decided by user-facing text. The row carries the fact instead.
    render(<MessageRow row={{ ...yours, sender: 'You', genericSender: false }} agent="seal-coder" detail={3} />)
    const article = screen.getByRole('article', { name: 'Message from You' })
    // A named sender keeps the label line, whatever they are called.
    expect(article.querySelector('.msg-meta')).not.toBeNull()
    expect(article.querySelector('.msg-foot')).toBeNull()
  })

  it('treats a web message as the reader\'s own, and drops its label', () => {
    render(<MessageRow row={{ ...yours, genericSender: true }} agent="seal-coder" detail={3} />)
    const article = screen.getByRole('article', { name: 'Message from You' })
    expect(article.querySelector('.msg-meta')).toBeNull()
    expect(article.querySelector('.msg-foot')).not.toBeNull()
  })
})
