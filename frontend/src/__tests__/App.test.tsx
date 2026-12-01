import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest'
import { render, screen, fireEvent, cleanup, waitFor, act } from '@testing-library/react'
import App from '../App'
import { pushWsEntry, pushWsActivity } from '../lib/streamClient'
import { WS_GRACE_MS } from '../hooks/useApi'
import type { SessionInfo, TranscriptEntry } from '../types'

// Mock the WS singleton so the stream-driven hooks (useListsStream,
// useTranscriptStream, useSessionActivityStream) never attempt a real
// WebSocket connection. The factory returns a SINGLE stable client (the
// hooks use `streamClient()` as a dep — a fresh object each call would
// re-trigger their effects every render and loop).
vi.mock('../lib/streamClient', () => {
  const unsub = () => {}
  // The WS is the live path for transcript entries: the backend broadcasts
  // each entry as it is written, and signals turn completion with a
  // 'harness-status: idle' activity. Tests drive both.
  const entryCbs = new Set<(e: unknown) => void>()
  const activityCbs = new Set<(sid: string, a: unknown) => void>()
  const client = {
    status: 'closed',
    focus: () => {},
    onEntry: (cb: (e: unknown) => void) => { entryCbs.add(cb); return () => { entryCbs.delete(cb) } },
    onActivity: (cb: (sid: string, a: unknown) => void) => { activityCbs.add(cb); return () => { activityCbs.delete(cb) } },
    onLists: () => unsub,
    onStatusChange: () => unsub,
    onAsk: () => unsub,
    onAskResolved: () => unsub,
    onAgentDefsChanged: () => unsub,
    onSkillsChanged: () => unsub,
    onReposChanged: () => unsub,
    onMachinesChanged: () => unsub,
    requestEntries: () => {},
    onEntriesChunk: () => unsub,
    lastError: () => null,
    reconnectAttempts: () => 0,
    reconnectNow: () => {},
  }
  const api = {
    streamClient: () => client,
    // Test drivers: deliver a WS entry / a turn-completion signal.
    pushWsEntry: (e: unknown) => { for (const cb of entryCbs) cb(e) },
    pushWsActivity: (sid: string, a: unknown) => { for (const cb of activityCbs) cb(sid, a) },
  }
  return api
})

// ── Mocks ──────────────────────────────────────────────────────────────────

// Capture fetch calls so tests can assert + supply responses.
type FetchCall = { url: string; init?: RequestInit }
const fetchCalls: FetchCall[] = []
let nextResponse: globalThis.Response = new globalThis.Response('{}', {
  status: 200,
  headers: { 'Content-Type': 'application/json' },
})

beforeEach(() => {
  fetchCalls.length = 0
  nextResponse = new globalThis.Response('{}', {
    status: 200,
    headers: { 'Content-Type': 'application/json' },
  })
  vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
    fetchCalls.push({ url, init })
    return nextResponse
  }))
})

afterEach(() => {
  vi.unstubAllGlobals()
  cleanup()
})

function setNextResponse(body: unknown, status = 200): void {
  nextResponse = new globalThis.Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  })
}

// ── Helpers ────────────────────────────────────────────────────────────────

function makeSession(overrides: Partial<SessionInfo> = {}): SessionInfo {
  return {
    id: 's1',
    agent: null,
    runtime: 'session:anthropic',
    machine: 'local',
    model: 'claude-sonnet-4-20250514',
    repoUrl: null,
    lastActive: new Date().toISOString(),
    createdAt: new Date('2024-01-01T00:00:00Z').toISOString(),
    description: null,
    autoSummary: null,
    firstMessageSnippet: null,
    channel: null,
    channelUserId: null,
    lastUserMessageAt: null,
    ...overrides,
  }
}

function makeEntry(overrides: Partial<TranscriptEntry> = {}): TranscriptEntry {
  return {
    id: 'e1',
    // The branch anchor: a real position in conversation.jsonl. Without it
    // the row offers no branch button (entryId is only a render index).
    convLen: 1,
    timestamp: '2024-06-01T12:00:00Z',
    direction: 'request',
    payload: JSON.stringify({ messages: [{ role: 'user', content: [{ type: 'text', text: 'hi' }] }] }),
    harness: null,
    model: 'claude-sonnet-4-20250514',
    channel: null,
    userId: null,
    internal: null,
    raw: '{}',
    ...overrides,
  }
}

/** Default fetch dispatcher: return empty arrays / sensible defaults per URL so
 *  the App renders against an empty-but-valid world. */
function defaultFetchDispatch(): void {
  vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
    fetchCalls.push({ url, init })
    let body: unknown = {}
    if (url === '/api/agents') body = []
    else if (url === '/api/providers') body = [{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4-20250514' }]
   else if (url === '/api/providers/all') body = [{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4-20250514', baseUrl: null, authStatus: 'api-key' }, { name: 'ollama', isDefault: false, defaultModel: null, baseUrl: null, authStatus: 'none' }]
   else if (url === '/api/providers/default') body = { provider: 'anthropic' }
    else if (url === '/api/providers/anthropic/models') body = [{ name: 'claude-sonnet-4-20250514', contextWindow: 200000 }]
    else if (url === '/api/sessions') body = []
    else if (url === '/api/sessions/archived') body = []
    else if (url === '/api/tabs') body = []
    else if (url === '/api/harnesses') body = []
    else if (url === '/api/harnesses/discover') body = []
    else if (url.includes('/questions')) body = []
    else if (url.includes('/transcript')) body = []
    return new globalThis.Response(JSON.stringify(body), {
      status: 200,
      headers: { 'Content-Type': 'application/json' },
    })
  }))
}

// ── Tests ──────────────────────────────────────────────────────────────────

describe('App — layout', () => {
  it('renders TopBar, Sidebar, ChatArea, and BottomBar chrome', () => {
    defaultFetchDispatch()
    render(<App />)
    // TopBar: brand appears (also as the default chat-agent name when nothing
    // is selected, so assert at least one occurrence) + the version pill.
    expect(screen.getAllByText('Seal Harness').length).toBeGreaterThanOrEqual(1)
    expect(screen.getByText('v0.1.0')).toBeTruthy()
    // Sidebar: Active Tabs + Recent Sessions headers always render (even
    // when empty) so the + buttons are always reachable.
    expect(screen.getByText('Active Tabs')).toBeTruthy()
    expect(screen.getByText('Recent Sessions')).toBeTruthy()
    // ChatArea: empty-state message (no selection → ChatArea empty state).
    expect(screen.getByText(/No messages yet|Select a session/i)).toBeTruthy()
    // BottomBar: token label + idle indicator.
    expect(screen.getByText('Tokens')).toBeTruthy()
    expect(screen.getByText('Idle')).toBeTruthy()
  })

  it('does NOT render any reference product name', () => {
    defaultFetchDispatch()
    const { container } = render(<App />)
    expect(container.textContent).not.toMatch(/pureclaw/i)
  })
})

describe('App — sidebar selection', () => {
  it('clicking a session in the sidebar focuses the chat area on that session', async () => {
    defaultFetchDispatch()
    // Override /api/sessions to return one session.
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      let body: unknown = []
      if (url === '/api/sessions') body = [makeSession({ id: 'sess-A', description: 'Session A' })]
      else if (url === '/api/agents') body = []
      else if (url === '/api/providers') body = [{ name: 'anthropic', isDefault: true }]
      return new globalThis.Response(JSON.stringify(body), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    // The session row renders in the sidebar's Recent Sessions.
    const row = await screen.findByText('Session A', {}, { timeout: 4000 })
    fireEvent.click(row)
    // The chat-header title should now read the session's title (the
    // EditableSessionTitle shows it).
    expect(screen.getAllByText('Session A').length).toBeGreaterThanOrEqual(1)
  })

  it('shows the session-level token count, not a count derived from the loaded window', async () => {
    // Regression for the reported bug: the status-bar `Tokens` number used to
    // be computed from `entries` — the chunk window the transcript view had
    // loaded — so scrolling (which replaces that window wholesale) changed it.
    // The count is now purely `SessionInfo.tokensUsed` (server-derived from the
    // whole session), so no amount of transcript loading can move it.
    defaultFetchDispatch()
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      fetchCalls.push({ url })
      let body: unknown = []
      if (url === '/api/sessions') {
        body = [makeSession({ id: 'sess-T', description: 'Token Sess', tokensUsed: 178300 })]
      } else if (url === '/api/agents') body = []
      else if (url === '/api/providers') body = [{ name: 'anthropic', isDefault: true }]
      return new globalThis.Response(JSON.stringify(body), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    const row = await screen.findByText('Token Sess', {}, { timeout: 4000 })
    fireEvent.click(row)
    // 178300 formats as "178.3k" (BottomBar.formatTokens).
    expect(await screen.findByText(/178\.3k/, {}, { timeout: 4000 })).toBeTruthy()
  })

  it('the empty-session form shows the "Add Seal Harness front matter" toggle, on by default', async () => {
    defaultFetchDispatch()
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      let body: unknown = []
      if (url === '/api/sessions') body = [makeSession({ id: 'sess-A', description: 'Session A' })]
      else if (url === '/api/agents') body = [{ name: 'zoe', isDefault: true }]
      else if (url === '/api/providers') body = [{ name: 'anthropic', isDefault: true }]
      else if (url === '/api/sessions/sess-A/agents') body = [{ name: 'zoe', isDefault: true }]
      return new globalThis.Response(JSON.stringify(body), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    const rows = await screen.findAllByText('Session A', {}, { timeout: 4000 })
    fireEvent.click(rows[0]!)
    const box = await screen.findByLabelText('Add Seal Harness front matter', {}, { timeout: 4000 })
    expect((box as HTMLInputElement).checked).toBe(true)
  })

  it('toggling the front matter off PUTs to the session and unchecks the box', async () => {
    defaultFetchDispatch()
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      let body: unknown = []
      if (url === '/api/sessions') body = [makeSession({ id: 'sess-A', description: 'Session A' })]
      else if (url === '/api/agents') body = [{ name: 'zoe', isDefault: true }]
      else if (url === '/api/providers') body = [{ name: 'anthropic', isDefault: true }]
      else if (url === '/api/sessions/sess-A/agents') body = [{ name: 'zoe', isDefault: true }]
      return new globalThis.Response(JSON.stringify(body), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    const rows = await screen.findAllByText('Session A', {}, { timeout: 4000 })
    fireEvent.click(rows[0]!)
    const box = await screen.findByLabelText('Add Seal Harness front matter', {}, { timeout: 4000 })
    fireEvent.click(box)
    await waitFor(() => {
      const call = fetchCalls.find((c) => c.url === '/api/sessions/sess-A/seal-front-matter')
      expect(call).toBeTruthy()
      expect(call!.init!.method).toBe('PUT')
      expect(JSON.parse(call!.init!.body as string)).toEqual({ enabled: false })
    })
    expect((box as HTMLInputElement).checked).toBe(false)
  })

  it('clicking the New Tab button opens the composer', async () => {
    defaultFetchDispatch()
    render(<App />)
    fireEvent.click(screen.getByLabelText('New tab'))
    // The composer renders its kind pills + a "Start a new tab" header.
    expect(screen.getByText('Start a new tab')).toBeTruthy()
    expect(screen.getByRole('radio', { name: 'AI Provider' })).toBeTruthy()
  })
})

describe('App — harness tab', () => {
  it('selecting a harness tab shows the HarnessControls pane', async () => {
    // Provide a harness tab in /api/tabs and a backing session in /api/sessions.
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      let body: unknown = []
      if (url === '/api/tabs') {
        body = [{
          index: 0,
          kind: 'harness',
          label: 'cc-window',
          status: 'idle',
          session_id: 'sess-H',
          origin: 'spawned',
          attach_command: 'tmux attach -t cc',
        }]
      } else if (url === '/api/sessions') {
        body = [makeSession({ id: 'sess-H', description: 'Harness Sess', agent: 'claude-code' })]
      } else if (url === '/api/agents') body = []
      else if (url === '/api/providers') body = [{ name: 'anthropic', isDefault: true }]
      return new globalThis.Response(JSON.stringify(body), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    // The harness tab appears in "Running Harnesses" AND its backing session
    // appears in "Recent Sessions" (both show the session title). Pick the
    // first match (the Running Harnesses row renders above Recent Sessions).
    await waitFor(() => {
      expect(screen.getAllByText('Harness Sess').length).toBeGreaterThanOrEqual(1)
    }, { timeout: 4000 })
    fireEvent.click(screen.getAllByText('Harness Sess')[0]!)
    // HarnessControls renders the "Destroy harness" button + the Status field.
    await waitFor(() => {
      expect(screen.getByText('Destroy harness')).toBeTruthy()
      expect(screen.getByText('Status')).toBeTruthy()
    })
  })
})

describe('App — send + branch', () => {
  it('sending a message calls the send hook (POST /api/sessions/:id/send)', async () => {
    // Provide a session + its transcript + a 200 send response.
    setNextResponse({ response: 'ok', kind: 'assistant' })
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      const method = init?.method ?? 'GET'
      if (url === '/api/sessions' && method === 'GET') {
        return new globalThis.Response(JSON.stringify([makeSession({ id: 'sess-send', description: 'Send Sess' })]), {
          status: 200, headers: { 'Content-Type': 'application/json' },
        })
      }
      if (url === '/api/sessions/sess-send/send' && method === 'POST') {
        return new globalThis.Response(JSON.stringify({ response: 'ok', kind: 'assistant' }), {
          status: 200, headers: { 'Content-Type': 'application/json' },
        })
      }
      if (url.includes('/api/sessions/sess-send/transcript') && method === 'GET') {
        return new globalThis.Response(JSON.stringify([]), {
          status: 200, headers: { 'Content-Type': 'application/json' },
        })
      }
      const body: unknown = url === '/api/agents' ? []
        : url === '/api/providers' ? [{ name: 'anthropic', isDefault: true }]
        : url === '/api/providers/anthropic/models' ? [{ name: 'claude-sonnet-4-20250514', contextWindow: 200000 }]
        : []
      return new globalThis.Response(JSON.stringify(body), {
        status: 200, headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    // Select the session.
    const row = await screen.findByText('Send Sess', {}, { timeout: 4000 })
    fireEvent.click(row)
    // Type a message + click Send.
    const textarea = screen.getByPlaceholderText(/Message/) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: 'hello world' } })
    fireEvent.click(screen.getByText('Send').closest('button')!)
    await waitFor(() => {
      expect(fetchCalls.some((c) => c.url === '/api/sessions/sess-send/send')).toBe(true)
    })
  })

  it('branch-from-here opens the composer with branchFrom set', async () => {
    // Provide a provider session + a transcript with one user entry.
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      const method = init?.method ?? 'GET'
      if (url === '/api/sessions' && method === 'GET') {
        return new globalThis.Response(JSON.stringify([makeSession({ id: 'sess-b', description: 'Branch Sess', runtime: 'session:anthropic' })]), {
          status: 200, headers: { 'Content-Type': 'application/json' },
        })
      }
      if (url.includes('/api/sessions/sess-b/transcript') && method === 'GET') {
        return new globalThis.Response(JSON.stringify([makeEntry({ id: 'be1' })]), {
          status: 200, headers: { 'Content-Type': 'application/json' },
        })
      }
      const body: unknown = url === '/api/agents' ? []
        : url === '/api/providers' ? [{ name: 'anthropic', isDefault: true }]
        : url === '/api/providers/anthropic/models' ? [{ name: 'claude-sonnet-4-20250514', contextWindow: 200000 }]
        : []
      return new globalThis.Response(JSON.stringify(body), {
        status: 200, headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    // Select the provider session.
    const row = await screen.findByText('Branch Sess', {}, { timeout: 4000 })
    fireEvent.click(row)
    // Wait for the transcript to render the user message ("hi"), then click the
    // branch button on that row.
    await screen.findByText('hi')
    fireEvent.click(screen.getByLabelText('branch session from here'))
    // The composer opens with the "Branch from here" header.
    expect(screen.getByText('Branch from here')).toBeTruthy()
  })

  it('W7 partition: a session in both tabs[].session_id AND recentSessions (buggy /api/lists) renders under Active Tabs only', async () => {
    // Simulate a backend that (incorrectly) returns the same session in both
    // the tabs list AND recentSessions. The Sidebar's defense-in-depth
    // filter must drop it from Recent Sessions so the sidebar shows it under
    // Active Tabs only (the W7 partition invariant). The backend's
    // partitionSessions guarantees mutual exclusion by construction; this
    // test pins the frontend safety net.
    const sess = makeSession({ id: 'dup-1', description: 'Dup Sess' })
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      let body: unknown = {}
      if (url === '/api/agents') body = []
      else if (url === '/api/providers') body = [{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4-20250514' }]
      else if (url === '/api/lists') {
        // Buggy shape: the session appears in both tabs[].session_id AND
        // recentSessions (a backend bug or a stale frame).
        body = {
          tabs: [{ index: 0, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'dup-1', ext_modified: false, stale: false, attach_command: null }],
          recentSessions: [sess],
          archivedSessions: [],
          tabSessions: [],
        }
      } else if (url === '/api/tabs') body = []
      else if (url === '/api/sessions') body = []
      else if (url === '/api/sessions/archived') body = []
      else if (url === '/api/harnesses') body = []
      else if (url.includes('/transcript')) body = []
      return new globalThis.Response(JSON.stringify(body), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    // Wait for /api/lists to populate. The session appears under Active Tabs.
    // The sidebar's defense-in-depth filter drops it from Recent Sessions,
    // so "Dup Sess" renders exactly once (under Active Tabs).
    await waitFor(() => {
      expect(screen.getAllByText('Dup Sess').length).toBe(1)
    }, { timeout: 4000 })
  })
})

// ── Tab name stability ──────────────────────────────────────────────────

describe('App — tab name stability', () => {
  it('tab name stays as the first message snippet when a second message is sent', async () => {
    // Regression: the optimistic snippet overlay was unconditionally set on
    // every send, so the tab name changed to the second message's snippet
    // instead of staying as the first message's snippet. The fix: only
    // set the snippet override when the session has no existing
    // firstMessageSnippet, and don't let applySnippet override an existing
    // backend-provided snippet.
    let sessionsCalls = 0
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      const method = init?.method ?? 'GET'
      if (url === '/api/agents') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/providers') return new globalThis.Response(JSON.stringify([{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4-20250514' }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/providers/anthropic/models') return new globalThis.Response(JSON.stringify([{ name: 'claude-sonnet-4-20250514', contextWindow: 200000 }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      // Legacy three-poll path: /api/tabs + /api/sessions (no /api/lists).
      if (url === '/api/tabs') {
        return new globalThis.Response(JSON.stringify([
          { index: 0, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-snippet', ext_modified: false, stale: false, attach_command: null },
        ]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      if (url === '/api/sessions' && method === 'GET') {
        sessionsCalls++
        // On the second poll (after first send), the backend provides
        // firstMessageSnippet from the first user message.
        const sess = sessionsCalls >= 2
          ? makeSession({ id: 'sess-snippet', description: null, firstMessageSnippet: 'first message text' })
          : makeSession({ id: 'sess-snippet', description: null, firstMessageSnippet: null })
        return new globalThis.Response(JSON.stringify([sess]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      if (url === '/api/sessions/archived') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/harnesses') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/harnesses/discover') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url.includes('/transcript')) return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/sessions/sess-snippet/send' && method === 'POST') {
        return new globalThis.Response(JSON.stringify({ response: 'ok', kind: 'assistant' }), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      if (url.includes('/questions')) return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      return new globalThis.Response('{}', { status: 200, headers: { 'Content-Type': 'application/json' } })
    }))
    render(<App />)
    // The tab appears in Active Tabs. Initially the session has no snippet,
    // so the label falls back to the session ID prefix. Select it.
    const tabRow = await screen.findByText('sess-snippet'.slice(0, 12), {}, { timeout: 4000 })
    fireEvent.click(tabRow)
    // Type the first message + send.
    let textarea = await screen.findByPlaceholderText(/Message/) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: 'first message text' } })
    fireEvent.click(screen.getByText('Send').closest('button')!)
    await waitFor(() => {
      expect(fetchCalls.some((c) => c.url === '/api/sessions/sess-snippet/send')).toBe(true)
    })
    // Wait for the tab label to show the first message's snippet
    // (optimistic overlay fills it immediately on send).
    await waitFor(() => {
      expect(screen.getByTitle('first message text')).toBeTruthy()
    })
    // Send a second message.
    textarea = screen.getByPlaceholderText(/Message/) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: 'second message text' } })
    fireEvent.click(screen.getByText('Send').closest('button')!)
    await waitFor(() => {
      expect(fetchCalls.filter((c) => c.url === '/api/sessions/sess-snippet/send').length).toBe(2)
    })
    // The tab label must still show the FIRST message's snippet, not the second.
    expect(screen.getByTitle('first message text')).toBeTruthy()
    expect(screen.queryByTitle('second message text')).toBeFalsy()
  })
})

// ── Tab close preserves the focused session ─────────────────────────────
// When the user closes a tab ABOVE the focused tab, the backend compacts the
// remaining tab indices. The frontend must re-select the focused session's
// new tab index — NOT keep the stale tab number (which would either jump to a
// different session or show nothing). These tests pin that behavior.

/** Close a session tab by marking the session finished.
 *
 *  Session rows no longer have a ✕ — the status control replaced it — and
 *  `Recent` is no longer a menu item (it is the default "no decision" value,
 *  and Recent Sessions is the union of finished + canceled + undecided). So the
 *  closest equivalent to the old "close to Recent" is `Finished`, which keeps
 *  the session in Recent Sessions while removing its tab — exactly what these
 *  tests need. */
async function closeSessionTab(row: Element) {
  const trigger = row.querySelector('[aria-haspopup="listbox"]') as HTMLElement
  expect(trigger).toBeTruthy()
  await act(async () => { fireEvent.click(trigger) })
  const finished = Array.from(document.querySelectorAll('[role="option"]'))
    .find((o) => o.textContent === 'Finished') as HTMLElement
  expect(finished).toBeTruthy()
  await act(async () => { fireEvent.click(finished) })
}

describe('App — selecting a parked session resumes it', () => {
  afterEach(() => {
    vi.useRealTimers()
  })

  it('opens a tab via the resume kind when the selected session has none', async () => {
    // This is the resumption story for Backlog / Icebox: those statuses hold a
    // session OUT of Active Tabs, so clicking one has to actually bring it
    // back, not merely render its transcript next to a sidebar that still
    // shows it parked.
    const parked = makeSession({ id: 'sess-parked', description: 'Parked work', sessionStatus: 'backlog' })
    const fetchCalls: { url: string; init?: RequestInit }[] = []
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      let body: unknown = {}
      if (url === '/api/agents') body = []
      else if (url === '/api/providers') body = [{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4-20250514' }]
      else if (url === '/api/providers/anthropic/models') body = [{ name: 'claude-sonnet-4-20250514', contextWindow: 200000 }]
      else if (url === '/api/lists') {
        body = {
          tabs: [],
          recentSessions: [],
          archivedSessions: [],
          tabSessions: [],
          statusSections: [{ status: 'backlog', sessions: [parked] }],
        }
      } else if (url === '/api/tabs') body = []
      else if (url === '/api/sessions') body = []
      else if (url === '/api/sessions/archived') body = []
      else if (url === '/api/harnesses') body = []
      else if (url === '/api/harnesses/discover') body = []
      else if (url === '/api/tabs/new' && init?.method === 'POST') {
        body = { tab_index: 0, session_id: 'sess-parked', kind: 'session:provider' }
      } else if (url.includes('/transcript')) body = []
      return new globalThis.Response(JSON.stringify(body), {
        status: 200, headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    // Expand the Backlog accordion and click the parked session.
    const header = await screen.findByTestId('status-header-backlog', {}, { timeout: 4000 })
    fireEvent.click(header)
    const row = await screen.findByText('Parked work')
    await act(async () => { fireEvent.click(row) })
    await waitFor(() => {
      const resume = fetchCalls.find(
        (c) => c.url === '/api/tabs/new' && c.init?.method === 'POST',
      )
      expect(resume).toBeTruthy()
      expect(String(resume!.init!.body)).toContain('"kind":"resume"')
      expect(String(resume!.init!.body)).toContain('"session_id":"sess-parked"')
    })
  })
})

describe('App — tab close preserves the focused session', () => {
  beforeEach(() => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    // jsdom's window.location persists across tests in the file; reset so
    // each case starts from a clean root (no leftover /tab/<n> selection).
    window.history.replaceState(null, '', '/')
  })
  afterEach(() => {
    vi.useRealTimers()
  })

  it('after closing a tab above the focused one, re-selects the same session at its new tab index', async () => {
    // Two tabs: index 0 = "Tab A", index 1 = "Tab B". User selects Tab B (the
    // lower one), then closes Tab A. After the backend compacts, Tab B becomes
    // index 0. The URL should reflect /tab/0 and the transcript for Tab B's
    // session stays on screen (no jump to Tab A's session).
    const tabASession = makeSession({ id: 'sess-A', description: 'Tab A' })
    const tabBSession = makeSession({ id: 'sess-B', description: 'Tab B' })
    let tabs = [
      { index: 0, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-A', ext_modified: false, stale: false, attach_command: null },
      { index: 1, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-B', ext_modified: false, stale: false, attach_command: null },
    ]
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      const method = init?.method ?? 'GET'
      let body: unknown = {}
      if (url === '/api/agents') body = []
      else if (url === '/api/providers') body = [{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4-20250514' }]
      else if (url === '/api/providers/anthropic/models') body = [{ name: 'claude-sonnet-4-20250514', contextWindow: 200000 }]
      else if (url === '/api/lists') {
        body = { tabs, recentSessions: [], archivedSessions: [], tabSessions: [tabASession, tabBSession] }
      } else if (url === '/api/tabs') body = tabs
      else if (url === '/api/sessions') body = []
      else if (url === '/api/sessions/archived') body = []
      else if (url === '/api/harnesses') body = []
      else if (url === '/api/harnesses/discover') body = []
      else if (url.includes('/transcript')) body = []
      else if (url.startsWith('/api/sessions/') && url.endsWith('/status') && method === 'PUT') {
        // Setting a status closes the tab server-side; mirror that here so the
        // compacted list arrives on the next poll. Session rows have no ✕ any
        // more — the status control replaced it, and `Recent` is the first
        // menu item (the same destination the ✕ used).
        const sid = url.slice('/api/sessions/'.length, -'/status'.length)
        tabs = tabs.filter((t) => t.session_id !== sid)
          .map((t, i) => ({ ...t, index: i }))
        body = { ok: true, sessionStatus: 'recent' }
      }
      else if (url.startsWith('/api/sessions/') && url.endsWith('/status') && method === 'PUT') {
        // Setting a status closes the tab server-side; mirror that here.
        const sid = url.slice('/api/sessions/'.length, -'/status'.length)
        tabs = tabs.filter((t) => t.session_id !== sid)
          .map((t, i) => ({ ...t, index: i }))
        body = { ok: true, sessionStatus: 'recent' }
      }
      else if (url === '/api/tabs/0/close' && method === 'POST') {
        // Compact: Tab A gone, Tab B slides to index 0.
        tabs = [{ index: 0, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-B', ext_modified: false, stale: false, attach_command: null }]
        body = null
      }
      return new globalThis.Response(JSON.stringify(body), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    // Wait for both tabs to render, then select Tab B (index 1).
    // Advance past the REST grace period so the first /api/lists poll fires.
    await act(async () => { await vi.advanceTimersByTimeAsync(WS_GRACE_MS + 100) })
    const tabBRow = await screen.findByText('Tab B')
    fireEvent.click(tabBRow)
    await waitFor(() => { expect(window.location.pathname).toBe('/tab/1') })
    // Close Tab A (index 0) via its row's Close button.
    const tabARowEl = screen.getByText('Tab A').closest('.agent-row')
    await closeSessionTab(tabARowEl!)
    // Tick the /api/lists poll so the compacted tab list arrives.
    await act(async () => { vi.advanceTimersByTimeAsync(3000) })
    // After the backend compacts, the focused session (sess-B) re-selects at
    // its new tab index (0). The URL updates to /tab/0 and Tab B stays on
    // screen — no jump to Tab A or to the empty state.
    await waitFor(() => {
      expect(window.location.pathname).toBe('/tab/0')
    })
    // Tab B's row is still rendered (its label resolves via the tab).
    expect(document.querySelector('.agent-row span[title="Tab B"]')).toBeTruthy()
  })

  it('after closing the focused tab itself, falls back to the bare session so the transcript stays', async () => {
    // Two tabs: index 0 = "Tab A", index 1 = "Tab B". User selects Tab B, then
    // closes Tab B itself. The session survives in Recent Sessions, so the
    // frontend should switch to `session:<id>` and keep the transcript on
    // screen (rather than blanking to the empty state).
    const tabASession = makeSession({ id: 'sess-A', description: 'Tab A' })
    const tabBSession = makeSession({ id: 'sess-B', description: 'Tab B' })
    let tabs = [
      { index: 0, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-A', ext_modified: false, stale: false, attach_command: null },
      { index: 1, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-B', ext_modified: false, stale: false, attach_command: null },
    ]
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      const method = init?.method ?? 'GET'
      let body: unknown = {}
      if (url === '/api/agents') body = []
      else if (url === '/api/providers') body = [{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4-20250514' }]
      else if (url === '/api/providers/anthropic/models') body = [{ name: 'claude-sonnet-4-20250514', contextWindow: 200000 }]
      else if (url === '/api/lists') {
        // tabSessions empty so the sidebar resolves labels via recentSessions;
        // the defense-in-depth filter drops tab-backed rows from the Recent
        // Sessions list while they're tabs.
        body = { tabs, recentSessions: [tabASession, tabBSession], archivedSessions: [], tabSessions: [] }
      } else if (url === '/api/tabs') body = tabs
      else if (url === '/api/sessions') body = []
      else if (url === '/api/sessions/archived') body = []
      else if (url === '/api/harnesses') body = []
      else if (url === '/api/harnesses/discover') body = []
      else if (url.includes('/transcript')) body = []
      else if (url.startsWith('/api/sessions/') && url.endsWith('/status') && method === 'PUT') {
        // Setting a status closes the tab server-side; mirror that here.
        const sid = url.slice('/api/sessions/'.length, -'/status'.length)
        tabs = tabs.filter((t) => t.session_id !== sid)
          .map((t, i) => ({ ...t, index: i }))
        body = { ok: true, sessionStatus: 'recent' }
      }
      else if (url === '/api/tabs/1/close' && method === 'POST') {
        // Close Tab B → only Tab A remains at index 0.
        tabs = [{ index: 0, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-A', ext_modified: false, stale: false, attach_command: null }]
        body = null
      }
      return new globalThis.Response(JSON.stringify(body), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    // Select Tab B (the lower tab). It appears in Active Tabs.
    // Advance past the REST grace period so the first /api/lists poll fires.
    await act(async () => { await vi.advanceTimersByTimeAsync(WS_GRACE_MS + 100) })
    const tabBRow = await screen.findByText('Tab B')
    fireEvent.click(tabBRow)
    await waitFor(() => { expect(window.location.pathname).toBe('/tab/1') })
    // Close Tab B (the focused tab) via its row's Close button. Use the
    // title attribute to disambiguate the tab-row label from the chat header
    // (both render "Tab B" once the tab is selected).
    const tabBLabel = document.querySelector('.agent-row span[title="Tab B"]') as HTMLElement
    const tabBRowEl = tabBLabel.closest('.agent-row')!
    await closeSessionTab(tabBRowEl!)
    await act(async () => { vi.advanceTimersByTimeAsync(3000) })
    // The focused session survives in Recent Sessions → re-select it as a
    // bare session so its transcript stays on screen.
    await waitFor(() => {
      expect(window.location.pathname).toBe('/session/sess-B')
    })
  })

  it('does NOT re-fetch the transcript when closing the focused tab (session id is stable across the compact)', async () => {
    // Regression: closing the focused tab caused `currentSessionId` to
    // briefly become null (the stale `tab:<idx>` no longer resolved before
    // the re-selection effect ran), which cleared the transcript and
    // triggered a duplicate seed fetch + "Loading..." flash. The fix holds
    // the pinned session id in `currentSessionId` across that window.
    const tabASession = makeSession({ id: 'sess-A', description: 'Tab A' })
    const tabBSession = makeSession({ id: 'sess-B', description: 'Tab B' })
    let tabs = [
      { index: 0, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-A', ext_modified: false, stale: false, attach_command: null },
      { index: 1, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-B', ext_modified: false, stale: false, attach_command: null },
    ]
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      const method = init?.method ?? 'GET'
      let body: unknown = {}
      if (url === '/api/agents') body = []
      else if (url === '/api/providers') body = [{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4-20250514' }]
      else if (url === '/api/providers/anthropic/models') body = [{ name: 'claude-sonnet-4-20250514', contextWindow: 200000 }]
      else if (url === '/api/lists') {
        body = { tabs, recentSessions: [tabASession, tabBSession], archivedSessions: [], tabSessions: [] }
      } else if (url === '/api/tabs') body = tabs
      else if (url === '/api/sessions') body = []
      else if (url === '/api/sessions/archived') body = []
      else if (url === '/api/harnesses') body = []
      else if (url === '/api/harnesses/discover') body = []
      else if (url.includes('/transcript')) body = []
      else if (url.startsWith('/api/sessions/') && url.endsWith('/status') && method === 'PUT') {
        // Setting a status closes the tab server-side; mirror that here.
        const sid = url.slice('/api/sessions/'.length, -'/status'.length)
        tabs = tabs.filter((t) => t.session_id !== sid)
          .map((t, i) => ({ ...t, index: i }))
        body = { ok: true, sessionStatus: 'recent' }
      }
      else if (url === '/api/tabs/1/close' && method === 'POST') {
        tabs = [{ index: 0, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-A', ext_modified: false, stale: false, attach_command: null }]
        body = null
      }
      return new globalThis.Response(JSON.stringify(body), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    // Select Tab B (index 1) and let its transcript seed land.
    // Advance past the REST grace period so the first /api/lists poll fires.
    await act(async () => { await vi.advanceTimersByTimeAsync(WS_GRACE_MS + 100) })
    const tabBRow = await screen.findByText('Tab B')
    fireEvent.click(tabBRow)
    await waitFor(() => { expect(window.location.pathname).toBe('/tab/1') })
    // Drain any in-flight seed fetch for sess-B.
    await act(async () => { vi.advanceTimersByTimeAsync(3000) })
    // Snapshot the transcript fetches observed so far (the initial seed for
    // sess-B should be among them).
    const transcriptFetchesBefore = fetchCalls.filter(
      (c) => c.url.includes('/transcript') && (c.init?.method ?? 'GET') === 'GET',
    ).length
    expect(transcriptFetchesBefore).toBeGreaterThanOrEqual(1)
    // Close Tab B (the focused tab).
    const tabBLabel = document.querySelector('.agent-row span[title="Tab B"]') as HTMLElement
    const tabBRowEl = tabBLabel.closest('.agent-row')!
    await closeSessionTab(tabBRowEl!)
    await act(async () => { vi.advanceTimersByTimeAsync(3000) })
    // The session survived (now selected as a bare session). The transcript
    // must NOT have been re-fetched — the focused session id never changed.
    await waitFor(() => { expect(window.location.pathname).toBe('/session/sess-B') })
    const transcriptFetchesAfter = fetchCalls.filter(
      (c) => c.url.includes('/transcript') && (c.init?.method ?? 'GET') === 'GET',
    ).length
    expect(transcriptFetchesAfter).toBe(transcriptFetchesBefore)
  })

  it('after closing a tab above the focused one in a 3-tab list, follows the focused session to its new index (not the stale tab number)', async () => {
    // Three tabs: 0 = A, 1 = B, 2 = C. User selects tab 1 (B). Closes tab 0
    // (above the focused one). Backend compacts: B slides to 0, C slides to 1.
    // The frontend MUST follow the focused SESSION (B → /tab/0), NOT stay on
    // the stale tab number /tab/1 (which now points at C). This pins the
    // regression where the pin-tracker re-read the tab at the stale index
    // (now C) and overwrote the pin before the re-selector ran.
    const tabASession = makeSession({ id: 'sess-A', description: 'Tab A' })
    const tabBSession = makeSession({ id: 'sess-B', description: 'Tab B' })
    const tabCSession = makeSession({ id: 'sess-C', description: 'Tab C' })
    let tabs = [
      { index: 0, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-A', ext_modified: false, stale: false, attach_command: null },
      { index: 1, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-B', ext_modified: false, stale: false, attach_command: null },
      { index: 2, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-C', ext_modified: false, stale: false, attach_command: null },
    ]
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      const method = init?.method ?? 'GET'
      let body: unknown = {}
      if (url === '/api/agents') body = []
      else if (url === '/api/providers') body = [{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4-20250514' }]
      else if (url === '/api/providers/anthropic/models') body = [{ name: 'claude-sonnet-4-20250514', contextWindow: 200000 }]
      else if (url === '/api/lists') {
        body = { tabs, recentSessions: [], archivedSessions: [], tabSessions: [tabASession, tabBSession, tabCSession] }
      } else if (url === '/api/tabs') body = tabs
      else if (url === '/api/sessions') body = []
      else if (url === '/api/sessions/archived') body = []
      else if (url === '/api/harnesses') body = []
      else if (url === '/api/harnesses/discover') body = []
      else if (url.includes('/transcript')) body = []
      else if (url.startsWith('/api/sessions/') && url.endsWith('/status') && method === 'PUT') {
        // Setting a status closes the tab server-side; mirror that here.
        const sid = url.slice('/api/sessions/'.length, -'/status'.length)
        tabs = tabs.filter((t) => t.session_id !== sid)
          .map((t, i) => ({ ...t, index: i }))
        body = { ok: true, sessionStatus: 'recent' }
      }
      else if (url === '/api/tabs/0/close' && method === 'POST') {
        // Compact: A gone. B → 0, C → 1.
        tabs = [
          { index: 0, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-B', ext_modified: false, stale: false, attach_command: null },
          { index: 1, kind: 'session:anthropic', label: null, status: 'idle', session_id: 'sess-C', ext_modified: false, stale: false, attach_command: null },
        ]
        body = null
      }
      return new globalThis.Response(JSON.stringify(body), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    }))
    render(<App />)
    // Select tab 1 (Tab B).
    // Advance past the REST grace period so the first /api/lists poll fires.
    await act(async () => { await vi.advanceTimersByTimeAsync(WS_GRACE_MS + 100) })
    const tabBRow = await screen.findByText('Tab B')
    fireEvent.click(tabBRow)
    await waitFor(() => { expect(window.location.pathname).toBe('/tab/1') })
    // Close tab 0 (Tab A) — the tab above the focused one.
    const tabARowEl = screen.getByText('Tab A').closest('.agent-row')
    await closeSessionTab(tabARowEl!)
    await act(async () => { vi.advanceTimersByTimeAsync(3000) })
    // The focused session (B) slides to index 0 → the URL must follow it to
    // /tab/0. Staying at /tab/1 would show Tab C's contents (the regression).
    await waitFor(() => {
      expect(window.location.pathname).toBe('/tab/0')
    })
    // Tab B is the selected row; Tab C is NOT on screen as the focused tab.
    expect(document.querySelector('.agent-row span[title="Tab B"]')).toBeTruthy()
    // The chat header reflects the focused session (Tab B), not Tab C.
    expect(document.querySelector('.editable-title-text')?.textContent).toBe('Tab B')
  })
})
// ── Slash bubble inline ordering ────────────────────────────────────────
// Slash-command output bubbles are transient (never persisted to the
// transcript). They must appear at the position the command occupied in
// the conversation flow — not pinned to the bottom and not reordered when
// new entries arrive. When a slash command runs between two transcript
// entries, its bubble must appear between them, not after the later one.

describe('App — slash bubble inline ordering', () => {
  beforeEach(() => {
    window.history.replaceState(null, '', '/')
  })

  it('slash bubble appears between earlier and later transcript entries, not pinned to the bottom', async () => {
    // The slash bubble captures the transcript-messages length when the
    // command response arrives (insertAt). The first entry ("first message")
    // is already in the transcript, so insertAt = 1. When the second entry
    // ("after slash") arrives later, the bubble stays at position 1 —
    // between the two transcript entries.
    let transcript = [
      makeEntry({ id: 'e1', timestamp: '2024-06-01T12:00:00Z',
        payload: JSON.stringify({ messages: [{ role: 'user', content: [{ type: 'text', text: 'first message' }] }] }) }),
    ]
    let sendCallCount = 0
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      const method = init?.method ?? 'GET'
      if (url === '/api/agents') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/providers') return new globalThis.Response(JSON.stringify([{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4-20250514' }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/providers/anthropic/models') return new globalThis.Response(JSON.stringify([{ name: 'claude-sonnet-4-20250514', contextWindow: 200000 }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/sessions' && method === 'GET')
        return new globalThis.Response(JSON.stringify([makeSession({ id: 'sess-slash', description: 'Slash Sess' })]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/sessions/archived') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/tabs') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/harnesses' || url === '/api/harnesses/discover') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url.includes('/api/sessions/sess-slash/transcript') && method === 'GET') {
        // Return the current transcript state (grows as sends produce entries).
        return new globalThis.Response(JSON.stringify(transcript), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      if (url === '/api/sessions/sess-slash/send' && method === 'POST') {
        sendCallCount++
        if (sendCallCount === 1) {
          // First send: slash command → kind: 'slash' response.
          return new globalThis.Response(JSON.stringify({ response: 'Available skills: ...', kind: 'slash' }), { status: 200, headers: { 'Content-Type': 'application/json' } })
        }
        // Second send: regular message → kind: 'assistant'.
        // Append a second user entry to the transcript.
        transcript = [...transcript, makeEntry({ id: 'e2', timestamp: '2024-06-01T12:00:05Z',
          payload: JSON.stringify({ messages: [{ role: 'user', content: [{ type: 'text', text: 'after slash' }] }] }) })]
        return new globalThis.Response(JSON.stringify({ response: 'ok', kind: 'assistant' }), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      if (url.includes('/questions')) return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      return new globalThis.Response('{}', { status: 200, headers: { 'Content-Type': 'application/json' } })
    }))
    render(<App />)
    // Select the session.
    const row = await screen.findByText('Slash Sess', {}, { timeout: 4000 })
    fireEvent.click(row)
    // Wait for the initial transcript entry to render.
    await screen.findByText('first message')

    // Send a slash command.
    let textarea = screen.getByPlaceholderText(/Message/) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: '/skill list' } })
    fireEvent.click(screen.getByText('Send').closest('button')!)
    await waitFor(() => {
      expect(fetchCalls.some((c) => c.url === '/api/sessions/sess-slash/send')).toBe(true)
    })
    // The slash bubble should appear with the command output text.
    await waitFor(() => {
      expect(screen.getByTestId('slash-bubble')).toBeTruthy()
    })
    expect(screen.getByText('Available skills: ...')).toBeTruthy()

    // Now send a regular message ("after slash").
    // Wait for the textarea to be available again (slash commands clear
    // the pending state, so the input is immediately usable).
    await waitFor(() => { expect(screen.getByPlaceholderText(/Message/)).not.toBeDisabled() })
    textarea = screen.getByPlaceholderText(/Message/) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: 'after slash' } })
    fireEvent.click(screen.getByText('Send').closest('button')!)
    await waitFor(() => {
      expect(fetchCalls.filter((c) => c.url === '/api/sessions/sess-slash/send').length).toBe(2)
    })
    // The backend broadcasts the new entry over the WS as it is written —
    // the WS is the live path; the HTTP re-seed is only a consistency check
    // that runs when the turn completes. Deliver the entry, then signal
    // turn completion. The pending message clears once entries.length
    // grows beyond entryCountAtSend. Wait for the typing indicator (from
    // the pending-thinking row) to disappear — that signals the pending
    // state has cleared and the transcript-derived rows are the only ones
    // left.
    await act(async () => {
      pushWsEntry(makeEntry({ id: 'e2', timestamp: '2024-06-01T12:00:05Z',
        payload: JSON.stringify({ messages: [{ role: 'user', content: [{ type: 'text', text: 'after slash' }] }] }) }))
      pushWsActivity('sess-slash', { kind: 'harness-status', status: 'idle' })
    })
    await waitFor(() => {
      expect(document.querySelector('.typing-dot')).toBeFalsy()
    })
    await waitFor(() => {
      expect(screen.getByText('after slash')).toBeTruthy()
    })

    // CRITICAL ASSERTION: The slash bubble must appear BEFORE "after slash"
    // in the DOM order — not pinned to the bottom and not reordered to the
    // top. The bubble was inserted at the position the command occupied
    // (after "first message", before "after slash") and must stay there.
    const slashBubble = screen.getByTestId('slash-bubble')
    const afterSlashRow = screen.getByText('after slash').closest('.message-group')
    expect(slashBubble).toBeTruthy()
    expect(afterSlashRow).toBeTruthy()
    // Compare DOM position: the slash bubble must come BEFORE "after slash"
    // in document order. `afterSlashRow.compareDocumentPosition(slashBubble)`
    // returns DOCUMENT_POSITION_PRECEDING (2) when slashBubble precedes
    // afterSlashRow — that is the correct (fixed) behavior. With the bug,
    // slashBubble follows afterSlashRow, which sets FOLLOWING (4) instead.
    const rel = afterSlashRow!.compareDocumentPosition(slashBubble)
    // slashBubble should PRECEDE afterSlashRow.
    expect(rel & Node.DOCUMENT_POSITION_PRECEDING).toBeTruthy()
  })
})

// ── A plain reply consumed as an ASK_HUMAN answer ─────────────────────────
// A chat channel with no answer buttons (Signal, Telegram) can only answer a
// pending ASK_HUMAN by sending plain text. The gateway now resolves that text
// as the answer and returns kind:"answer" instead of starting a turn — so NO
// transcript entry ever arrives for it. The optimistic pending bubble is
// cleared by transcript growth, which never happens: it must be cleared on a
// kind:"answer" response too, and the "✓ <answer>" confirmation must be shown
// as a transient bubble (the same slot slash-command output uses).
describe('App — plain reply consumed as an ask answer', () => {
  it('clears the pending bubble and shows the ✓ confirmation for kind:"answer"', async () => {
    const transcript = [
      makeEntry({ id: 'e1', timestamp: '2024-06-01T12:00:00Z',
        payload: JSON.stringify({ messages: [{ role: 'user', content: [{ type: 'text', text: 'first message' }] }] }) }),
    ]
    const json = (body: unknown) =>
      new globalThis.Response(JSON.stringify(body), { status: 200, headers: { 'Content-Type': 'application/json' } })
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      const method = init?.method ?? 'GET'
      if (url === '/api/agents') return json([])
      if (url === '/api/providers') return json([{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4-20250514' }])
      if (url === '/api/providers/anthropic/models') return json([{ name: 'claude-sonnet-4-20250514', contextWindow: 200000 }])
      if (url === '/api/sessions' && method === 'GET') return json([makeSession({ id: 'sess-ask', description: 'Ask Sess' })])
      if (url === '/api/sessions/archived') return json([])
      if (url === '/api/tabs') return json([])
      if (url === '/api/harnesses' || url === '/api/harnesses/discover') return json([])
      if (url.includes('/api/sessions/sess-ask/transcript') && method === 'GET') return json(transcript)
      if (url === '/api/sessions/sess-ask/send' && method === 'POST') {
        // The message answered a pending question: no turn, no WS entry.
        return json({ kind: 'answer', response: '✓ main' })
      }
      if (url.includes('/questions')) return json([])
      return json({})
    }))
    render(<App />)
    const row = await screen.findByText('Ask Sess', {}, { timeout: 4000 })
    fireEvent.click(row)
    await screen.findByText('first message')

    const textarea = screen.getByPlaceholderText(/Message/) as HTMLTextAreaElement
    fireEvent.change(textarea, { target: { value: '1' } })
    fireEvent.click(screen.getByText('Send').closest('button')!)
    await waitFor(() => {
      expect(fetchCalls.some((c) => c.url === '/api/sessions/sess-ask/send')).toBe(true)
    })
    // The confirmation is surfaced ...
    await waitFor(() => {
      expect(screen.getByTestId('slash-bubble')).toBeTruthy()
    })
    expect(screen.getByText('✓ main')).toBeTruthy()
    // ... labelled as an answer, not as command output ...
    expect(screen.getByText(/sent as the answer/)).toBeTruthy()
    expect(screen.queryByText(/command output/)).toBeFalsy()
    // ... and the optimistic pending bubble is gone (no turn will ever
    // produce the transcript entry that normally clears it).
    await waitFor(() => {
      expect(document.querySelector('.typing-dot')).toBeFalsy()
    })
  })
})

// ── Pending message must not cross sessions ──────────────────────────────
// When the user sends a message in session A and switches to session B
// before the response arrives, the optimistic pending message (and its
// thinking indicator) must NOT appear in session B's transcript. The
// pending state is session-scoped: it belongs to the session that was
// focused when the send was initiated.

describe('App — pending message does not cross sessions', () => {
  it('optimistic pending message from session A does not appear when switching to session B', async () => {
    // Two sessions in the sidebar. The user selects sess-A, types a message,
    // and sends it (creating a pendingMessage). Before the POST resolves,
    // the user clicks sess-B in the sidebar. The pending message "hello
    // from A" must NOT appear in sess-B's transcript view.
    vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
      fetchCalls.push({ url, init })
      const method = init?.method ?? 'GET'
      if (url === '/api/agents') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/providers') return new globalThis.Response(JSON.stringify([{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4-20250514' }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/providers/anthropic/models') return new globalThis.Response(JSON.stringify([{ name: 'claude-sonnet-4-20250514', contextWindow: 200000 }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/tabs') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/sessions' && method === 'GET') {
        return new globalThis.Response(JSON.stringify([
          makeSession({ id: 'sess-A', description: 'Session A' }),
          makeSession({ id: 'sess-B', description: 'Session B' }),
        ]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      if (url === '/api/sessions/archived') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/harnesses') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/harnesses/discover') return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url.includes('/transcript')) return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url.includes('/questions')) return new globalThis.Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      // The send POST — return slowly (but we don't need to actually delay;
      // we just need the pending state to exist when we switch sessions).
      if (url === '/api/sessions/sess-A/send' && method === 'POST') {
        return new globalThis.Response(JSON.stringify({ response: 'ok', kind: 'assistant' }), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      return new globalThis.Response('{}', { status: 200, headers: { 'Content-Type': 'application/json' } })
    }))
    render(<App />)

    // Wait for both sessions to render in the sidebar.
    const rowA = await screen.findByText('Session A', {}, { timeout: 4000 })
    await screen.findByText('Session B', {}, { timeout: 4000 })

    // Select session A.
    fireEvent.click(rowA)
    // Wait for the textarea to appear.
    const textarea = await screen.findByPlaceholderText(/Message/) as HTMLTextAreaElement
    // Type a message and send it.
    fireEvent.change(textarea, { target: { value: 'hello from A' } })
    fireEvent.click(screen.getByText('Send').closest('button')!)

    // The optimistic pending message "hello from A" should appear in A's view.
    await screen.findByText('hello from A')

    // Now switch to session B.
    act(() => {
      fireEvent.click(screen.getByText('Session B'))
    })

    // CRITICAL ASSERTION: The pending message from session A must NOT
    // appear in session B's transcript. Give React time to flush all
    // updates from the session switch, then check the DOM.
    await act(async () => { /* flush */ })
    await act(async () => { /* flush again for async fetches */ })
    expect(screen.queryByText('hello from A')).toBeNull()
  })
})
