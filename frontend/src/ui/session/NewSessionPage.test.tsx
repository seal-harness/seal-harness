import { act, fireEvent, render, screen } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createDrafts, type Drafts } from '../../core/drafts/drafts'
import type { HttpResponse } from '../../core/ports'
import { createStore } from '../../core/store'
import type { ConnState } from '../../core/connection/socket'
import type { LiveConnection } from '../../core/stream/live'
import { PortsProvider } from '../bind/core'
import { LiveProvider } from '../bind/live'
import { NEW_SESSION_DRAFT, NewSessionPage } from './NewSessionPage'

const ATTACHMENTS = {
  limits: { maxUnsentMbPerSession: 200, maxFileMb: 20, maxFilesPerMessage: 10 },
  defaults: { maxUnsentMbPerSession: 200, maxFileMb: 20, maxFilesPerMessage: 10 },
  bounds: {
    maxUnsentMbPerSession: { min: 1, max: 2000 },
    maxFileMb: { min: 1, max: 200 },
    maxFilesPerMessage: { min: 1, max: 100 },
  },
}

const OLLAMA = {
  name: 'ollama', type: 'ollama', isDefault: true, defaultModel: 'llama3.2', models: ['llama3.2'],
  baseUrl: null, authStatus: 'keyless', requiresBaseUrl: false, requiresName: false,
  readiness: 'ready', readinessModels: 1, listedModels: [], listedAt: null,
}

/** The gateway a start needs: one usable provider, no repository, nothing remembered. */
function gateway(start: () => HttpResponse | Promise<HttpResponse>, send: () => HttpResponse | Promise<HttpResponse>) {
  return (method: string, path: string): HttpResponse | Promise<HttpResponse> | null => {
    const route = `${method} ${path}`
    switch (route) {
      case 'GET /api/agents': return { status: 200, body: [] }
      case 'GET /api/providers': return { status: 200, body: [{ name: 'ollama', configured: true, models: ['llama3.2'] }] }
      case 'GET /api/providers/all': return { status: 200, body: [OLLAMA] }
      case 'GET /api/repos': return { status: 200, body: [] }
      case 'GET /api/ui/state': return { status: 200, body: { last_options: null, custom_models: [], repo_history: [] } }
      case 'GET /api/machines': return { status: 200, body: { machines: [], default: null } }
      case 'GET /api/settings/attachments': return { status: 200, body: ATTACHMENTS }
      case 'POST /api/sessions/new': return start()
      case 'POST /api/sessions/s1/send': return send()
      default: return null
    }
  }
}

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
  const view = render(
    <PortsProvider ports={fake.ports}>
      <LiveProvider live={fakeLive()}>
        <NewSessionPage drafts={drafts} first={false} />
      </LiveProvider>
    </PortsProvider>,
  )
  return { fake, drafts, view }
}

const box = () => screen.getByRole('textbox', { name: 'First message to the agent' })
const startButton = () => screen.getByRole('button', { name: 'Start session' })
const flush = async () => { for (let i = 0; i < 6; i++) await act(() => new Promise<void>((r) => setTimeout(r, 0))) }

/** Type a prompt and press Start; the gateway's answers are the test's to hold. */
async function startWith(text: string) {
  fireEvent.change(box(), { target: { value: text } })
  fireEvent.click(startButton())
  await flush()
}

it('a started session takes its text with it: the next session starts from an empty box', async () => {
  const { drafts } = show(gateway(
    () => ({ status: 200, body: { session_id: 's1' } }),
    () => ({ status: 200, body: { kind: 'queued', response: null, session_id: null } }),
  ))
  await flush()
  await startWith('Add a test for the cron parser')
  expect(drafts.draft(NEW_SESSION_DRAFT).get().text).toBe('')
})

it('the text is gone even when the person left the page while the session was starting', async () => {
  let created!: (r: HttpResponse) => void
  const held = new Promise<HttpResponse>((resolve) => { created = resolve })
  const { drafts, view } = show(gateway(() => held, () => ({ status: 200, body: { kind: 'queued', response: null, session_id: null } })))
  await flush()
  await startWith('Check the backup job')
  // Away to another session while the gateway still decides.
  view.unmount()
  await act(async () => { created({ status: 200, body: { session_id: 's1' } }); await held })
  await flush()
  expect(drafts.draft(NEW_SESSION_DRAFT).get().text).toBe('')
})

it('only the text that went leaves: what was typed for the next session while the start ran stays', async () => {
  let created!: (r: HttpResponse) => void
  const held = new Promise<HttpResponse>((resolve) => { created = resolve })
  const { drafts, view } = show(gateway(() => held, () => ({ status: 200, body: { kind: 'queued', response: null, session_id: null } })))
  await flush()
  await startWith('Add a test for the cron parser')
  // The gateway is slow; the person leaves and starts typing the next prompt.
  view.unmount()
  drafts.set(NEW_SESSION_DRAFT, 'Next: write the release notes')
  await act(async () => { created({ status: 200, body: { session_id: 's1' } }); await held })
  await flush()
  expect(drafts.draft(NEW_SESSION_DRAFT).get().text).toBe('Next: write the release notes')
})

it('a start that never proved it made no session keeps the text, and so does a setup that failed', async () => {
  const { drafts, view } = show(gateway(
    () => ({ status: 200, body: { session_id: 's1' } }),
    () => ({ status: 400, body: { error: 'busy' } }),
  ))
  await flush()
  await startWith('Rename the module')
  expect(drafts.draft(NEW_SESSION_DRAFT).get().text).toBe('Rename the module')
  expect(screen.getByRole('status')).toHaveTextContent('Your message is still here.')
  view.unmount()
})

it('Send again from the notice clears it once the session has the message', async () => {
  let attempt = 0
  const { drafts } = show(gateway(
    () => ({ status: 200, body: { session_id: 's1' } }),
    () => (++attempt === 1 ? { status: 409, body: { error: 'busy' } } : { status: 200, body: { kind: 'queued', response: null, session_id: null } }),
  ))
  await flush()
  await startWith('Fix the flaky test')
  expect(drafts.draft(NEW_SESSION_DRAFT).get().text).toBe('Fix the flaky test')
  fireEvent.click(screen.getByRole('button', { name: 'Send again' }))
  await flush()
  expect(drafts.draft(NEW_SESSION_DRAFT).get().text).toBe('')
})
