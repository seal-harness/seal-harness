import { act, cleanup, fireEvent, render, screen } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import type { ConnState } from '../../core/connection/socket'
import { createDrafts, type Drafts } from '../../core/drafts/drafts'
import type { HttpResponse } from '../../core/ports'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import type { Lists, SessionInfo } from '../../core/wire/session'
import { PortsProvider } from '../bind/core'
import { LiveProvider } from '../bind/live'
import { ForkDraftPage, forkDraftKey } from './ForkDraftPage'

const session: SessionInfo = {
  id: 's1', agent: 'reviewer', model: 'llama3.2', runtime: 'session:ollama', channel: null, channelUserId: null,
  repoUrl: null, description: 'Rename the module', autoSummary: null, firstMessageSnippet: 'Rename the module',
  createdAt: '2026-11-30T10:00:00Z', lastActive: '2026-11-30T10:00:00Z', tokensUsed: null, tokensTotal: null,
  lastEntryId: '4', lastEntryAt: '2026-11-30T10:00:00Z', machine: 'local',
}
const lists: Lists = { tabSessions: [], recentSessions: [session], archivedSessions: [], workingSessionIds: [], needsYouSessionIds: [] }

const KEY = forkDraftKey('s1', 4)

/** Enough of a live connection for the fork page's model picker. */
function fakeLive(): LiveConnection {
  return {
    state: createStore<ConnState>({ s: 'live' }),
    catchingUp: createStore(false),
    features: createStore<readonly string[] | null>([]),
    onFrame: () => () => {},
    onCatchUp: () => () => {},
  } as unknown as LiveConnection
}

function show(route: (method: string, path: string) => HttpResponse | Promise<HttpResponse> | null) {
  const fake = createFakePorts()
  fake.answerHttp((req) => route(req.method, req.path) ?? { status: 404, body: { error: `unexpected ${req.method} ${req.path}` } })
  const drafts: Drafts = createDrafts(fake.ports.tabStore)
  render(
    <PortsProvider ports={fake.ports}>
      <LiveProvider live={fakeLive()}>
        <ForkDraftPage id="s1" at={4} lists={lists} drafts={drafts} />
      </LiveProvider>
    </PortsProvider>,
  )
  return { fake, drafts }
}

const box = () => screen.getByRole('textbox', { name: 'First message to the fork' })
const flush = async () => { for (let i = 0; i < 6; i++) await act(() => new Promise<void>((r) => setTimeout(r, 0))) }

const transcript = (): HttpResponse => ({ status: 200, body: [] })

it('a fork that started takes its message with it, also when the page was left while it was starting', async () => {
  let created!: (r: HttpResponse) => void
  const held = new Promise<HttpResponse>((resolve) => { created = resolve })
  const { drafts } = show((method, path) => {
    if (method === 'GET' && path.startsWith('/api/sessions/s1/transcript')) return transcript()
    if (method === 'POST' && path === '/api/sessions/new') return held
    if (method === 'POST' && path === '/api/sessions/s2/send') return { status: 200, body: { kind: 'queued', response: null, session_id: null } }
    return null
  })
  await flush()
  fireEvent.change(box(), { target: { value: 'Do it differently' } })
  fireEvent.click(screen.getByRole('button', { name: 'Start fork' }))
  // Away from the page while the gateway still decides.
  cleanup()
  await act(async () => { created({ status: 200, body: { session_id: 's2' } }); await held })
  await flush()
  expect(drafts.draft(KEY).get().text).toBe('')
})

it('a fork whose message Seal did not take keeps the text, as its notice says', async () => {
  const { drafts } = show((method, path) => {
    if (method === 'GET' && path.startsWith('/api/sessions/s1/transcript')) return transcript()
    if (method === 'POST' && path === '/api/sessions/new') return { status: 200, body: { session_id: 's2' } }
    if (method === 'POST' && path === '/api/sessions/s2/send') return { status: 409, body: { error: 'busy' } }
    return null
  })
  await flush()
  fireEvent.change(box(), { target: { value: 'Do it differently' } })
  fireEvent.click(screen.getByRole('button', { name: 'Start fork' }))
  await flush()
  expect(drafts.draft(KEY).get().text).toBe('Do it differently')
  expect(screen.getByRole('status')).toHaveTextContent('Your message is still here.')
})
