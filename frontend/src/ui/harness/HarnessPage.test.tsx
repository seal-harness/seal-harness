import { fireEvent, render, screen } from '@testing-library/react'
import type { HttpRequest } from '../../core/ports'
import type { Lists, OpenTab, SessionInfo } from '../../core/wire/session'
import { PortsProvider } from '../bind/core'
import { portsAnswering } from '../setup/testing'
import { HarnessGroup } from './HarnessGroup'
import { HarnessPage } from './HarnessPage'

const tab = (index: number, more: Partial<OpenTab> = {}): OpenTab => ({
  index, kind: 'harness', label: `build-${index}`, status: 'running', sessionId: null, edited: false, stale: false, origin: null, attachCommand: null, ...more,
})

const session: SessionInfo = {
  id: 's1', agent: 'coder', model: 'qwen3', runtime: 'r', channel: 'web', channelUserId: null, repoUrl: null, description: 'Fix the build',
  autoSummary: null, firstMessageSnippet: null, createdAt: '', lastActive: '', tokensUsed: null, tokensTotal: null, lastEntryId: null, lastEntryAt: null, mark: 'active',
}

const lists = (tabs: OpenTab[]): Lists =>
  ({ tabSessions: [session], recentSessions: [], archivedSessions: [], workingSessionIds: [], needsYouSessionIds: [], tabs })

const LOOK = { fields: ['channel', 'model', 'machine'] as const, now: Date.parse('2026-01-01T12:00:00Z') }

function seal() {
  return portsAnswering((req: HttpRequest) => (req.method === 'POST' && req.path.startsWith('/api/tabs/') ? { status: 204, body: null } : null))
}

function page(tabs: OpenTab[], index = 0) {
  const s = seal()
  render(<PortsProvider ports={s.ports}><HarnessPage index={index} lists={lists(tabs)} /></PortsProvider>)
  return s
}

it('shows the status, the session it works in, its agent and model, and the attach command', () => {
  page([tab(0, { sessionId: 's1', stale: true, attachCommand: 'tmux attach -t seal:3' })])
  expect(screen.getByRole('heading', { name: 'Fix the build' })).toBeInTheDocument()
  expect(screen.getByText('Running')).toBeInTheDocument()
  expect(screen.getByText(/stale/)).toBeInTheDocument()
  expect(screen.getByRole('link', { name: /Fix the build.*s1/ })).toHaveAttribute('href', '/sessions/s1')
  expect(screen.getByText('coder')).toBeInTheDocument()
  expect(screen.getByText('qwen3')).toBeInTheDocument()
  expect(screen.getByText('tmux attach -t seal:3')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Copy command' })).toBeInTheDocument()
})

it('destroys a harness Seal started at once, and an adopted one only after a second yes', async () => {
  const s = page([tab(0), tab(1, { origin: 'adopted' })], 1)
  expect(screen.getByRole('button', { name: 'Release (stop managing)' })).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Destroy harness' }))
  expect(s.seen.filter((r) => r.method === 'POST')).toEqual([])
  expect(screen.getByText(/kill the underlying tmux window/)).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Cancel' }))
  fireEvent.click(screen.getByRole('button', { name: 'Destroy harness' }))
  fireEvent.click(screen.getByRole('button', { name: 'Confirm destroy' }))
  await screen.findByRole('button', { name: 'Destroy harness' })
  expect(s.seen.filter((r) => r.method === 'POST')).toMatchObject([{ path: '/api/tabs/1/destroy', body: { confirm_adopted: true } }])
})

it('a spawned harness has no Release; Destroy sends no confirmation', async () => {
  const s = page([tab(0, { origin: 'spawned' })])
  expect(screen.queryByRole('button', { name: /Release/ })).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Destroy harness' }))
  await vi.waitFor(() => expect(s.seen.filter((r) => r.method === 'POST')).toMatchObject([{ path: '/api/tabs/0/destroy', body: { confirm_adopted: false } }]))
})

it('a dead harness is dismissed, a live one closed; an edited one can be acknowledged', async () => {
  const s = page([tab(0, { status: 'exited', edited: true })])
  expect(screen.getByText('Exited')).toBeInTheDocument()
  expect(screen.queryByRole('button', { name: 'Close tab' })).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Acknowledge' }))
  await vi.waitFor(() => expect(s.seen.map((r) => r.path)).toContain('/api/tabs/0/acknowledge'))
  await vi.waitFor(() => expect(screen.getByRole('button', { name: 'Dismiss' })).toBeEnabled())
  fireEvent.click(screen.getByRole('button', { name: 'Dismiss' }))
  await vi.waitFor(() => expect(s.seen.map((r) => r.path)).toContain('/api/tabs/0/dismiss'))
})

it('a live harness can be closed', async () => {
  const s = page([tab(0)])
  expect(screen.queryByRole('button', { name: 'Dismiss' })).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Close tab' }))
  await vi.waitFor(() => expect(s.seen.map((r) => r.path)).toContain('/api/tabs/0/close'))
})

it('says when the harness is no longer open', () => {
  page([], 4)
  expect(screen.getByText(/no longer open/)).toBeInTheDocument()
})

it('the Harnesses group lists harnesses with their status and marks, and can be closed', () => {
  const s = seal()
  render(<PortsProvider ports={s.ports}><HarnessGroup lists={lists([tab(0, { origin: 'adopted', edited: true }), tab(1, { kind: 'shell', label: null, status: 'orphaned' }), tab(2, { kind: 'session:provider', label: null, sessionId: 's1' })])} activeIndex={1} look={LOOK} /></PortsProvider>)
  const links = screen.getAllByRole('link')
  expect(links.map((a) => a.getAttribute('href'))).toEqual(['/sessions/harness/0', '/sessions/harness/1'])
  expect(links[0]).toHaveTextContent(/build-0.*Running · adopted.*edited/)
  expect(links[1]).toHaveTextContent(/Shell.*Orphaned · raw/)
  expect(links[1]).toHaveAttribute('aria-current', 'page')
  fireEvent.click(screen.getByRole('button', { name: /Harnesses/ }))
  expect(screen.queryAllByRole('link')).toEqual([])
})

it("a harness row shows its session's details and age, its tab character, and tooltips", () => {
  const s = seal()
  const l: Lists = {
    ...lists([tab(11, { sessionId: 's2', origin: 'spawned' })]),
    tabSessions: [{ ...session, id: 's2', machine: 'builder', lastActive: '2026-01-01T11:00:00Z' }],
    needsYouSessionIds: ['s2'],
  }
  render(<PortsProvider ports={s.ports}><HarnessGroup lists={l} look={LOOK} /></PortsProvider>)
  const row = screen.getByRole('link')
  expect(row).toHaveTextContent(/Fix the build.*Running · spawned · Web · qwen3 · on builder/)
  expect(row).toHaveTextContent('1h')
  expect(screen.getByRole('img', { name: 'Needs you' })).toBeInTheDocument()
  expect(screen.getByRole('img', { name: 'Tab b' })).toHaveAttribute('title', 'Tab b. From Telegram or Signal: /b <message>')
  expect(screen.getByText('Fix the build')).toHaveAttribute('title', 'Fix the build')
  expect(screen.getByText('qwen3')).toHaveAttribute('title', 'Model: qwen3')
  expect(screen.getByText('spawned')).toHaveAttribute('title', 'Seal started this harness')
})

it('the harness page says how a chat channel writes to it, and copies the start of such a message', async () => {
  const writeText = vi.fn(() => Promise.resolve())
  Object.assign(navigator, { clipboard: { writeText } })
  page([tab(0), tab(3, { sessionId: 's1' })], 3)
  expect(screen.getByText('/3 <message>')).toBeInTheDocument()
  expect(screen.getByText('This machine')).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Copy /3' }))
  await vi.waitFor(() => expect(writeText).toHaveBeenCalledWith('/3 '))
})
