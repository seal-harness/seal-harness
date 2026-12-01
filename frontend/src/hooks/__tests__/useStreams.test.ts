import { describe, it, expect, vi } from 'vitest'
import { renderHook, act } from '@testing-library/react'
import { useListsStream } from '../useListsStream'
import { useTranscriptStream, reconcileEntries, prependChunkEntries, _resetDataCacheForTests } from '../useTranscriptStream'
import { useSessionActivityStream, applyActivity, clearUnread } from '../useSessionActivityStream'
import type { StreamClient, ListsSnapshot, ActivityEvent, SessionActivityState } from '../../types/stream'
import type { TranscriptEntry } from '../../types'

/** Build a fake StreamClient whose listeners we can drive from tests. */
function fakeClient(): StreamClient & {
  pushLists(s: ListsSnapshot): void
  pushEntry(e: TranscriptEntry): void
  pushActivity(sid: string, a: ActivityEvent): void
  pushAsk(sid: string, ask: { id: string; question: string }): void
  pushAskResolved(sid: string, ask: { id: string; resolution: string }): void
  setStatus(s: StreamClient['status']): void
  setError(e: string | null): void
  pushEntriesChunk(sid: string, chunk: { entries: TranscriptEntry[]; hasMore: boolean; totalCount?: number; requestBefore: string | null }): void
  requestEntriesCalls: { sessionId: string; before: string | null; limit: number }[]
} {
  const listsCbs = new Set<(s: ListsSnapshot) => void>()
  const entryCbs = new Set<(e: TranscriptEntry) => void>()
  const activityCbs = new Set<(sid: string, a: ActivityEvent) => void>()
  const statusCbs = new Set<(s: StreamClient['status']) => void>()
  const askCbs = new Set<(sid: string, ask: { id: string; question: string }) => void>()
  const askResolvedCbs = new Set<(sid: string, ask: { id: string; resolution: string }) => void>()
  const agentDefsChangedCbs = new Set<() => void>()
  const skillsChangedCbs = new Set<() => void>()
  const reposChangedCbs = new Set<() => void>()
  const machinesChangedCbs = new Set<() => void>()
  const requestEntriesCalls: { sessionId: string; before: string | null; limit: number }[] = []
  const entriesChunkCbs = new Set<(sessionId: string, chunk: { entries: TranscriptEntry[]; hasMore: boolean; totalCount?: number; requestBefore: string | null }) => void>()
  let lastError: string | null = null
  let reconnectAttempts = 0
  let reconnectNowCalls = 0
  return {
    status: 'live' as StreamClient['status'],
    focus: () => {},
    onEntry: (cb) => { entryCbs.add(cb); return () => { entryCbs.delete(cb) } },
    onActivity: (cb) => { activityCbs.add(cb); return () => { activityCbs.delete(cb) } },
    onLists: (cb) => { listsCbs.add(cb); return () => { listsCbs.delete(cb) } },
    onStatusChange: (cb) => { statusCbs.add(cb); return () => { statusCbs.delete(cb) } },
    onAsk: (cb) => { askCbs.add(cb); return () => { askCbs.delete(cb) } },
    onAskResolved: (cb) => { askResolvedCbs.add(cb); return () => { askResolvedCbs.delete(cb) } },
    onAgentDefsChanged: (cb) => { agentDefsChangedCbs.add(cb); return () => { agentDefsChangedCbs.delete(cb) } },
    onSkillsChanged: (cb) => { skillsChangedCbs.add(cb); return () => { skillsChangedCbs.delete(cb) } },
    onReposChanged: (cb) => { reposChangedCbs.add(cb); return () => { reposChangedCbs.delete(cb) } },
    onMachinesChanged: (cb) => { machinesChangedCbs.add(cb); return () => { machinesChangedCbs.delete(cb) } },
    lastError: () => lastError,
    reconnectAttempts: () => reconnectAttempts,
    reconnectNow: () => { reconnectNowCalls += 1 },
    requestEntries: (sessionId: string, before: string | null, limit: number) => { requestEntriesCalls.push({ sessionId, before, limit }) },
    onEntriesChunk: (cb) => { entriesChunkCbs.add(cb); return () => { entriesChunkCbs.delete(cb) } },
    // test drivers:
    pushLists: (s) => { for (const cb of listsCbs) cb(s) },
    pushEntry: (e) => { for (const cb of entryCbs) cb(e) },
    pushActivity: (sid, a) => { for (const cb of activityCbs) cb(sid, a) },
    pushAsk: (sid, ask) => { for (const cb of askCbs) cb(sid, ask) },
    pushAskResolved: (sid, ask) => { for (const cb of askResolvedCbs) cb(sid, ask) },
    setStatus: (s) => { for (const cb of statusCbs) cb(s); },
    setError: (e) => { lastError = e },
    setReconnectAttempts: (n) => { reconnectAttempts = n; for (const cb of statusCbs) cb('reconnecting') },
    getReconnectNowCalls: () => reconnectNowCalls,
    pushEntriesChunk: (sid, chunk) => { for (const cb of entriesChunkCbs) cb(sid, chunk) },
    requestEntriesCalls,
  } as StreamClient & {
    pushLists: (s: ListsSnapshot) => void
    pushEntry: (e: TranscriptEntry) => void
    pushActivity: (sid: string, a: ActivityEvent) => void
    pushAsk: (sid: string, ask: { id: string; question: string }) => void
    pushAskResolved: (sid: string, ask: { id: string; resolution: string }) => void
    setStatus: (s: StreamClient['status']) => void
    setError: (e: string | null) => void
    setReconnectAttempts: (n: number) => void
    getReconnectNowCalls: () => number
    pushEntriesChunk: (sid: string, chunk: { entries: TranscriptEntry[]; hasMore: boolean; totalCount?: number; requestBefore: string | null }) => void
    requestEntriesCalls: { sessionId: string; before: string | null; limit: number }[]
  }
}

function makeEntry(id: string, ts: string, payload = 'hi'): TranscriptEntry {
  return { id, timestamp: ts, direction: 'response', payload, harness: null, model: 'm', channel: null, userId: null, internal: null, raw: '{}' }
}

// ── useListsStream ───────────────────────────────────────────────────────

describe('useListsStream', () => {
  it('populates tabs + sessions from a lists snapshot', () => {
    const c = fakeClient()
    const { result } = renderHook(() => useListsStream(c))
    act(() => {
      c.pushLists({
        tabs: [{ index: 0, kind: 'session:anthropic', label: null, status: 'running', session_id: 's1' }],
        recentSessions: [{ id: 's2', agent: null, runtime: 'r', model: 'm', lastActive: 't', createdAt: 't', description: null, autoSummary: null, firstMessageSnippet: null, channel: null, machine: 'local', channelUserId: null, lastUserMessageAt: null, repoUrl: null }],
        archivedSessions: [],
        tabSessions: [],
      })
    })
    expect(result.current.tabs).toHaveLength(1)
    expect(result.current.tabs[0]!.index).toBe(0)
    expect(result.current.recentSessions).toHaveLength(1)
    expect(result.current.recentSessions[0]!.id).toBe('s2')
  })

  it('maps snake_case tab wire fields to camelCase TabInfo', () => {
    const c = fakeClient()
    const { result } = renderHook(() => useListsStream(c))
    act(() => {
      c.pushLists({
        tabs: [{ index: 0, kind: 'harness', label: 'win', status: 'exited', session_id: null, ext_modified: true, stale: false, origin: 'adopted', attach_command: 'tmux attach -t w' }],
        recentSessions: [], archivedSessions: [], tabSessions: [],
      })
    })
    const t = result.current.tabs[0]!
    expect(t.extModified).toBe(true)
    expect(t.origin).toBe('adopted')
    expect(t.attachCommand).toBe('tmux attach -t w')
  })
})

// ── useTranscriptStream ─────────────────────────────────────────────────

describe('reconcileEntries', () => {
  const e1 = makeEntry('e1', '2026-01-01T00:00:00Z')
  const e2 = makeEntry('e2', '2026-01-01T00:00:01Z')

  it('appends a new entry at the end (append-only — no timestamp sort)', () => {
    expect(reconcileEntries([e2], e1)).toEqual([e2, e1])
  })

  it('replaces an existing entry with a matching id in place', () => {
    const e1Update = { ...e1, payload: 'updated' }
    const result = reconcileEntries([e1, e2], e1Update)
    expect(result).toHaveLength(2)
    expect(result[0]!.payload).toBe('updated')
    expect(result[1]).toBe(e2)
  })

  it('appends to an empty list', () => {
    expect(reconcileEntries([], e1)).toEqual([e1])
  })

  it('evicts a streaming placeholder when a finalized entry arrives', () => {
    const streaming = { ...makeEntry('streaming', '2026-01-01T00:00:02Z'), streaming: true }
    const finalized = makeEntry('real-1', '2026-01-01T00:00:02Z')
    // A streaming placeholder is in the list, then a finalized entry with a
    // DIFFERENT id arrives. The streaming placeholder is replaced IN PLACE
    // (not evicted + appended) to keep the array position stable.
    const result = reconcileEntries([e1, streaming], finalized)
    expect(result).toHaveLength(2)
    expect(result[0]!.id).toBe('e1')
    expect(result[1]!.id).toBe('real-1')
    expect(result.find((e) => e.streaming)).toBeUndefined()
  })

  it('does not evict streaming entries when an entry-update arrives', () => {
    const streaming = { ...makeEntry('streaming', '2026-01-01T00:00:02Z'), streaming: true }
    const update = { ...makeEntry('streaming', '2026-01-01T00:00:02Z', 'growing text'), streaming: true }
    // An entry-update (streaming: true) replaces the streaming placeholder in
    // place by id — it should NOT evict it.
    const result = reconcileEntries([e1, streaming], update)
    expect(result).toHaveLength(2)
    expect(result[1]!.streaming).toBe(true)
    expect(result[1]!.payload).toBe('growing text')
  })
})

describe('useTranscriptStream turn-completion re-seed', () => {
  // The re-seed after a send used to fire when POST /send RETURNED — but
  // the backend forks the turn and returns immediately, so the re-seed
  // always saw a pre-turn transcript (measured: re-seed at t+4ms saw 0
  // entries; the first entry landed at t+1033ms). The re-seed now fires
  // when the turn actually COMPLETES, signalled by the WS
  // 'harness-status: idle' activity for the focused session.
  const stubFetch = (body: string = '[]') =>
    vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) {
        return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      return new Response(body, { status: 200, headers: { 'Content-Type': 'application/json' } })
    })

  const seedFetches = (m: ReturnType<typeof vi.fn>) =>
    m.mock.calls.filter((c) => String(c[0]).includes('/transcript')).length

  it(`re-seeds when the focused session's turn completes`, async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    const fetchMock = stubFetch()
    vi.stubGlobal('fetch', fetchMock)
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    expect(seedFetches(fetchMock)).toBe(1)

    // The turn ends -> the harness goes idle -> re-seed.
    await act(async () => {
      c.pushActivity('s1', { kind: 'harness-status', status: 'idle' })
      await new Promise((r) => setTimeout(r, 10))
    })
    expect(seedFetches(fetchMock)).toBe(2)
    expect(result.current.entries).toEqual([])
    vi.unstubAllGlobals()
  })

  it(`does NOT re-seed when a DIFFERENT session's turn completes`, async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    const fetchMock = stubFetch()
    vi.stubGlobal('fetch', fetchMock)
    renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    expect(seedFetches(fetchMock)).toBe(1)

    await act(async () => {
      c.pushActivity('s2', { kind: 'harness-status', status: 'idle' })
      await new Promise((r) => setTimeout(r, 10))
    })
    expect(seedFetches(fetchMock)).toBe(1)
    vi.unstubAllGlobals()
  })

  it('does NOT re-seed on the initial load (no turn has completed)', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    const fetchMock = stubFetch()
    vi.stubGlobal('fetch', fetchMock)
    renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    expect(seedFetches(fetchMock)).toBe(1)
    vi.unstubAllGlobals()
  })

  it('re-seeds merge new entries rather than replacing what is shown', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    let call = 0
    const fetchMock = vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) {
        return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      call += 1
      const body = call === 1
        ? JSON.stringify([makeEntry('e1', '2026-01-01T00:00:00Z')])
        : JSON.stringify([makeEntry('e1', '2026-01-01T00:00:00Z'), makeEntry('e2', '2026-01-01T00:00:01Z')])
      return new Response(body, { status: 200, headers: { 'Content-Type': 'application/json' } })
    })
    vi.stubGlobal('fetch', fetchMock)
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    expect(result.current.entries).toHaveLength(1)

    await act(async () => {
      c.pushActivity('s1', { kind: 'harness-status', status: 'idle' })
      await new Promise((r) => setTimeout(r, 10))
    })
    expect(result.current.entries).toHaveLength(2)
    expect(result.current.entries[1]!.id).toBe('e2')
    vi.unstubAllGlobals()
  })
})

describe('useTranscriptStream', () => {
  it('returns empty entries when sessionId is null', () => {
    const c = fakeClient()
    const { result } = renderHook(() => useTranscriptStream(null, c))
    expect(result.current.entries).toEqual([])
  })

  it('streams entries for the focused session via onEntry', async () => {
    const c = fakeClient()
    // Stub fetch for the seed.
    vi.stubGlobal('fetch', vi.fn(async () => new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })))
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    // Let the seed fetch resolve first (so it doesn't overwrite the WS entry).
    await act(async () => { await Promise.resolve() })
    // Push a WS entry.
    await act(async () => {
      c.pushEntry(makeEntry('e1', '2026-01-01T00:00:00Z'))
    })
    expect(result.current.entries).toHaveLength(1)
    expect(result.current.entries[0]!.id).toBe('e1')
    vi.unstubAllGlobals()
  })
  it('does NOT wipe entries when sessionId transitions to null after having data', async () => {
    // Regression: when currentSessionId briefly becomes null during a
    // session switch (e.g., a React batching edge case), the entries
    // should NOT be cleared to []. Clearing entries causes the transcript
    // to flicker — messages disappear and reappear. The entries will be
    // replaced when the new session's data loads.
    _resetDataCacheForTests()
    const c = fakeClient()
    const seedEntries = [makeEntry('e1', '2026-01-01T00:00:00Z'), makeEntry('e2', '2026-01-01T00:00:01Z')]
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) {
        return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      return new Response(JSON.stringify(seedEntries), {
        status: 200, headers: { 'Content-Type': 'application/json' }
      })
    }))
    const { result, rerender } = renderHook(
      ({ sid }) => useTranscriptStream(sid, c),
      { initialProps: { sid: 's1' as string | null } },
    )
    // Let the seed fetch resolve (StrictMode double-invoke + fetch + res.text()).
    await act(async () => {
      await new Promise(r => setTimeout(r, 10))
    })
    expect(result.current.entries).toHaveLength(2)

    // Switch to null — entries should NOT be wiped.
    rerender({ sid: null })
    expect(result.current.entries).toHaveLength(2)
    expect(result.current.entries[0]!.id).toBe('e1')

    // Switch to a new session — entries should be replaced with new seed.
    const newSeed = [makeEntry('f1', '2026-01-02T00:00:00Z')]
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) {
        return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      return new Response(JSON.stringify(newSeed), {
        status: 200, headers: { 'Content-Type': 'application/json' }
      })
    }))
    rerender({ sid: 's2' })
    await act(async () => {
      await new Promise(r => setTimeout(r, 10))
    })
    expect(result.current.entries).toHaveLength(1)
    expect(result.current.entries[0]!.id).toBe('f1')
    vi.unstubAllGlobals()
  })
})

  it('loads initial entries via HTTP with hasMore/totalCount headers', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    const seedEntries = [makeEntry('e1', '2026-01-01T00:00:00Z'), makeEntry('e2', '2026-01-01T00:00:01Z')]
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      return new Response(JSON.stringify(seedEntries), { status: 200, headers: { 'Content-Type': 'application/json', 'X-Has-More': 'true', 'X-Total-Count': '10' } })
    }))
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise(r => setTimeout(r, 10)) })
    expect(result.current.entries).toHaveLength(2)
    expect(result.current.loading).toBe(false)
    expect(result.current.hasMore).toBe(true)
    expect(result.current.totalCount).toBe(10)
    vi.unstubAllGlobals()
  })

  it('loadOlder prepends older entries via WS requestEntries', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    const seedEntries = [makeEntry('e5', '2026-01-01T00:00:04Z')]
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      return new Response(JSON.stringify(seedEntries), { status: 200, headers: { 'Content-Type': 'application/json', 'X-Has-More': 'true', 'X-Total-Count': '10' } })
    }))
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise(r => setTimeout(r, 10)) })
    expect(result.current.entries).toHaveLength(1)
    expect(result.current.hasMore).toBe(true)
    // Load older via WS
    await act(async () => { result.current.loadOlder() })
    expect(c.requestEntriesCalls).toHaveLength(1)
    expect(c.requestEntriesCalls[0]!.before).toBe('e5')
    expect(result.current.loadingMore).toBe(true)
    // Server responds with older entries
    await act(async () => {
      c.pushEntriesChunk('s1', {
        entries: [makeEntry('e3', '2026-01-01T00:00:02Z'), makeEntry('e4', '2026-01-01T00:00:03Z')],
        hasMore: true,
        totalCount: 10,
        requestBefore: 'e5',
      })
    })
    expect(result.current.entries).toHaveLength(3)
    expect(result.current.entries[0]!.id).toBe('e3')
    expect(result.current.entries[1]!.id).toBe('e4')
    expect(result.current.entries[2]!.id).toBe('e5')
    expect(result.current.loadingMore).toBe(false)
    vi.unstubAllGlobals()
  })

  it('loadOlder does nothing when hasMore is false', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      return new Response(JSON.stringify([makeEntry('e1', '2026-01-01T00:00:00Z')]), { status: 200, headers: { 'Content-Type': 'application/json', 'X-Has-More': 'false', 'X-Total-Count': '1' } })
    }))
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise(r => setTimeout(r, 10)) })
    expect(result.current.hasMore).toBe(false)
    await act(async () => { result.current.loadOlder() })
    expect(c.requestEntriesCalls).toHaveLength(0)
    vi.unstubAllGlobals()
  })

  it('loadOlder does nothing when loadingMore is true', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      return new Response(JSON.stringify([makeEntry('e1', '2026-01-01T00:00:00Z')]), { status: 200, headers: { 'Content-Type': 'application/json', 'X-Has-More': 'true', 'X-Total-Count': '10' } })
    }))
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise(r => setTimeout(r, 10)) })
    expect(result.current.hasMore).toBe(true)
    // First loadOlder sets loadingMore=true
    await act(async () => { result.current.loadOlder() })
    expect(c.requestEntriesCalls).toHaveLength(1)
    expect(result.current.loadingMore).toBe(true)
    // Second loadOlder should be a no-op (loadingMore is true)
    await act(async () => { result.current.loadOlder() })
    expect(c.requestEntriesCalls).toHaveLength(1)
    // Server responds — loadingMore resets
    await act(async () => {
      c.pushEntriesChunk('s1', {
        entries: [makeEntry('e0', '2026-01-01T00:00:00Z')],
        hasMore: false,
        totalCount: 10,
        requestBefore: 'e1',
      })
    })
    expect(result.current.loadingMore).toBe(false)
    expect(result.current.hasMore).toBe(false)
    vi.unstubAllGlobals()
  })

  it('loadFromBeginning uses pinned first chunk on second call (no WS request)', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    const seedEntries = [makeEntry('e5', '2026-01-01T00:00:04Z')]
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      return new Response(JSON.stringify(seedEntries), { status: 200, headers: { 'Content-Type': 'application/json', 'X-Has-More': 'true', 'X-Total-Count': '100' } })
    }))
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise(r => setTimeout(r, 10)) })
    // First loadFromBeginning sends WS request
    await act(async () => { result.current.loadFromBeginning() })
    expect(c.requestEntriesCalls).toHaveLength(1)
    expect(c.requestEntriesCalls[0]!.before).toBe('__beginning__')
    // Server responds with beginning entries
    const begEntries = [makeEntry('e0', '2026-01-01T00:00:00Z'), makeEntry('e1', '2026-01-01T00:00:01Z')]
    await act(async () => {
      c.pushEntriesChunk('s1', {
        entries: begEntries,
        hasMore: true,
        totalCount: 100,
        requestBefore: '__beginning__',
      })
    })
    expect(result.current.entries).toHaveLength(2)
    expect(result.current.entries[0]!.id).toBe('e0')
    // Second loadFromBeginning should use pinned cache — no WS request
    await act(async () => { result.current.loadFromBeginning() })
    expect(c.requestEntriesCalls).toHaveLength(1) // still 1, no new WS call
    expect(result.current.entries).toHaveLength(2)
    expect(result.current.entries[0]!.id).toBe('e0')
    vi.unstubAllGlobals()
  })

  it('loadLatest uses pinned last chunk from initial seed (no WS request)', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    const seedEntries = [makeEntry('e5', '2026-01-01T00:00:04Z')]
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      return new Response(JSON.stringify(seedEntries), { status: 200, headers: { 'Content-Type': 'application/json', 'X-Has-More': 'true', 'X-Total-Count': '100' } })
    }))
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise(r => setTimeout(r, 10)) })
    expect(result.current.entries).toHaveLength(1)
    // The initial HTTP seed pins the last chunk, so loadLatest should
    // use the pinned cache instead of sending a WS request.
    await act(async () => { result.current.loadLatest() })
    expect(c.requestEntriesCalls).toHaveLength(0) // no WS request — pinned hit
    expect(result.current.entries).toHaveLength(1)
    expect(result.current.entries[0]!.id).toBe('e5')
    vi.unstubAllGlobals()
  })

  it('isViewingLatest is true after initial HTTP seed', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    const seedEntries = [makeEntry('e5', '2026-01-01T00:00:04Z')]
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      return new Response(JSON.stringify(seedEntries), { status: 200, headers: { 'Content-Type': 'application/json', 'X-Has-More': 'true', 'X-Total-Count': '100' } })
    }))
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise(r => setTimeout(r, 10)) })
    expect(result.current.isViewingLatest).toBe(true)
    vi.unstubAllGlobals()
  })

  it('isViewingLatest is false after loadFromBeginning', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    const seedEntries = [makeEntry('e5', '2026-01-01T00:00:04Z')]
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      return new Response(JSON.stringify(seedEntries), { status: 200, headers: { 'Content-Type': 'application/json', 'X-Has-More': 'true', 'X-Total-Count': '100' } })
    }))
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise(r => setTimeout(r, 10)) })
    expect(result.current.isViewingLatest).toBe(true)
    // Trigger loadFromBeginning — sends WS request
    await act(async () => { result.current.loadFromBeginning() })
    // Server responds with beginning entries
    const begEntries = [makeEntry('e0', '2026-01-01T00:00:00Z')]
    await act(async () => {
      c.pushEntriesChunk('s1', {
        entries: begEntries,
        hasMore: true,
        totalCount: 100,
        requestBefore: '__beginning__',
      })
    })
    expect(result.current.isViewingLatest).toBe(false)
    vi.unstubAllGlobals()
  })

  it('isViewingLatest is true after loadLatest (following loadFromBeginning)', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    const seedEntries = [makeEntry('e5', '2026-01-01T00:00:04Z')]
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      return new Response(JSON.stringify(seedEntries), { status: 200, headers: { 'Content-Type': 'application/json', 'X-Has-More': 'true', 'X-Total-Count': '100' } })
    }))
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise(r => setTimeout(r, 10)) })
    // Jump to beginning
    await act(async () => { result.current.loadFromBeginning() })
    await act(async () => {
      c.pushEntriesChunk('s1', {
        entries: [makeEntry('e0', '2026-01-01T00:00:00Z')],
        hasMore: true,
        totalCount: 100,
        requestBefore: '__beginning__',
      })
    })
    expect(result.current.isViewingLatest).toBe(false)
    // Now call loadLatest — should use pinned cache (from initial seed)
    await act(async () => { result.current.loadLatest() })
    expect(result.current.isViewingLatest).toBe(true)
    vi.unstubAllGlobals()
  })


describe('prependChunkEntries', () => {
  it('prepends older entries before existing', () => {
    const existing = [makeEntry('e3', 't3'), makeEntry('e4', 't4')]
    const older = [makeEntry('e1', 't1'), makeEntry('e2', 't2')]
    expect(prependChunkEntries(existing, older)).toEqual([
      makeEntry('e1', 't1'), makeEntry('e2', 't2'),
      makeEntry('e3', 't3'), makeEntry('e4', 't4'),
    ])
  })

  it('deduplicates by id (existing entry wins)', () => {
    const existing = [makeEntry('e2', 't2'), makeEntry('e3', 't3')]
    const older = [makeEntry('e1', 't1'), makeEntry('e2', 't2-old')]
    const result = prependChunkEntries(existing, older)
    expect(result).toHaveLength(3)
    expect(result[1]!.id).toBe('e2')
    // The existing entry wins — older duplicate is dropped.
  })

  it('handles empty older array', () => {
    const existing = [makeEntry('e1', 't1')]
    expect(prependChunkEntries(existing, [])).toEqual([makeEntry('e1', 't1')])
  })
})

// ── useSessionActivityStream ────────────────────────────────────────────

describe('applyActivity', () => {
  it('increments unread + sets lastEntryAt on entry-at', () => {
    const result = applyActivity({}, 's1', { kind: 'entry-at', timestamp: 't1' })
    expect(result['s1']!.unread).toBe(1)
    expect(result['s1']!.lastEntryAt).toBe('t1')
  })

  it('sets harness on harness-status', () => {
    const result = applyActivity({}, 's1', { kind: 'harness-status', status: 'thinking' })
    expect(result['s1']!.harness).toBe('thinking')
  })

  it('is a no-op when harness-status carries the same value', () => {
    const before = { s1: { harness: 'idle' as const, unread: 0, lastEntryAt: null, seenAt: null, toolCall: null } }
    const result = applyActivity(before, 's1', { kind: 'harness-status', status: 'idle' })
    expect(result).toBe(before)
  })

  it('on thinking → idle, stamps lastEntryAt + bumps unread (non-focused tab gets a new reply)', () => {
    // A non-focused thinking tab finishes its turn. The backend's entry
    // frames only go to the focused session's WS subscriber, so without
    // this signal the tab would stay Idle Read forever. The thinking→idle
    // transition is the evidence a new assistant reply landed.
    const before = { s1: { harness: 'thinking' as const, unread: 0, lastEntryAt: null, seenAt: null, toolCall: null } }
    const result = applyActivity(before, 's1', { kind: 'harness-status', status: 'idle' })
    expect(result['s1']!.harness).toBe('idle')
    expect(result['s1']!.unread).toBe(1)
    expect(result['s1']!.lastEntryAt).not.toBeNull()
  })

  it('on thinking → idle, preserves an existing lastEntryAt only if newer (does not regress)', () => {
    // The transition stamps now; an older lastEntryAt must not survive.
    const oldTs = '2020-01-01T00:00:00.000Z'
    const before = { s1: { harness: 'thinking' as const, unread: 2, lastEntryAt: oldTs, seenAt: null, toolCall: null } }
    const result = applyActivity(before, 's1', { kind: 'harness-status', status: 'idle' })
    expect(result['s1']!.unread).toBe(3)
    expect(result['s1']!.lastEntryAt).not.toBe(oldTs)
  })

  it('on idle → thinking, does NOT bump unread (turn start is not a new reply)', () => {
    const before = { s1: { harness: 'idle' as const, unread: 0, lastEntryAt: null, seenAt: null, toolCall: null } }
    const result = applyActivity(before, 's1', { kind: 'harness-status', status: 'thinking' })
    expect(result['s1']!.harness).toBe('thinking')
    expect(result['s1']!.unread).toBe(0)
    expect(result['s1']!.lastEntryAt).toBeNull()
  })

  it('seeds a default state on session-created only when the session is new', () => {
    const result = applyActivity({}, 's1', { kind: 'session-created', session: { id: 's1', runtime: 'r', model: 'm', channel: 'cli', created_at: 't', last_active: 't' } })
    expect(result['s1']).toBeDefined()
    expect(result['s1']!.unread).toBe(0)
    // Second time → no-op.
    const result2 = applyActivity(result, 's1', { kind: 'session-created', session: { id: 's1', runtime: 'r', model: 'm', channel: 'cli', created_at: 't', last_active: 't' } })
    expect(result2).toBe(result)
  })

  it('sets seenAt on reply-delivered (advances forward only)', () => {
    const before = { s1: { harness: null as never, unread: 2, lastEntryAt: 't', seenAt: '2024-01-01T00:00:00.000Z', toolCall: null } }
    const r1 = applyActivity(before, 's1', { kind: 'reply-delivered', timestamp: '2025-01-01T00:00:00.000Z' })
    expect(r1['s1']!.seenAt).toBe('2025-01-01T00:00:00.000Z')
    // An older delivered timestamp does NOT regress seenAt.
    const r2 = applyActivity(r1, 's1', { kind: 'reply-delivered', timestamp: '2023-01-01T00:00:00.000Z' })
    expect(r2['s1']!.seenAt).toBe('2025-01-01T00:00:00.000Z')
    // A malformed timestamp does NOT regress seenAt (defensive).
    const r3 = applyActivity(r1, 's1', { kind: 'reply-delivered', timestamp: 'not-a-date' })
    expect(r3['s1']!.seenAt).toBe('2025-01-01T00:00:00.000Z')
  })

  it('sets toolCall on tool-call activity', () => {
    const result = applyActivity({}, 's1', { kind: 'tool-call', tool: 'SHELL_EXEC', input: '{"command":"make lint"}' })
    expect(result['s1']!.toolCall).toEqual({ tool: 'SHELL_EXEC', input: '{"command":"make lint"}' })
  })

  it('clears toolCall on thinking → idle (the turn finished)', () => {
    const before = { s1: { harness: 'thinking' as const, unread: 0, lastEntryAt: null, seenAt: null, toolCall: { tool: 'SHELL_EXEC', input: '{"command":"make lint"}' } } }
    const result = applyActivity(before, 's1', { kind: 'harness-status', status: 'idle' })
    expect(result['s1']!.toolCall).toBeNull()
  })

  it('clears toolCall on idle → thinking (new turn, stale tool from prior turn)', () => {
    const before = { s1: { harness: 'idle' as const, unread: 0, lastEntryAt: null, seenAt: null, toolCall: { tool: 'FILE_READ', input: '{"path":"foo.hs"}' } } }
    const result = applyActivity(before, 's1', { kind: 'harness-status', status: 'thinking' })
    expect(result['s1']!.toolCall).toBeNull()
  })

  it('updates toolCall when a second tool call starts (replaces the prior)', () => {
    const before = { s1: { harness: 'thinking' as const, unread: 0, lastEntryAt: null, seenAt: null, toolCall: { tool: 'FILE_READ', input: '{"path":"a.hs"}' } } }
    const result = applyActivity(before, 's1', { kind: 'tool-call', tool: 'SHELL_EXEC', input: '{"command":"make test"}' })
    expect(result['s1']!.toolCall).toEqual({ tool: 'SHELL_EXEC', input: '{"command":"make test"}' })
  })
})

describe('clearUnread', () => {
  it('zeros the unread counter for a session', () => {
    const before = { s1: { harness: null, unread: 5, lastEntryAt: 't', seenAt: null, toolCall: null } }
    const result = clearUnread(before, 's1')
    expect(result['s1']!.unread).toBe(0)
  })

  it('is a no-op when unread is already 0 and seenAt is already at-or-after the focus timestamp', () => {
    const before = { s1: { harness: null, unread: 0, lastEntryAt: null, seenAt: '2099-01-01T00:00:00.000Z', toolCall: null } }
    expect(clearUnread(before, 's1', '2099-01-01T00:00:00.000Z')).toBe(before)
  })

  it('marks the session seen at the focus timestamp (advances seenAt forward only)', () => {
    const before = { s1: { harness: null, unread: 0, lastEntryAt: 't', seenAt: '2024-01-01T00:00:00.000Z', toolCall: null } }
    const result = clearUnread(before, 's1', '2025-01-01T00:00:00.000Z')
    expect(result['s1']!.seenAt).toBe('2025-01-01T00:00:00.000Z')
    // An older focus timestamp does NOT regress seenAt.
    const result2 = clearUnread(result, 's1', '2023-01-01T00:00:00.000Z')
    expect(result2['s1']!.seenAt).toBe('2025-01-01T00:00:00.000Z')
  })

  it('seeds a default seen state for a previously-unknown session', () => {
    const before = {} as Record<string, SessionActivityState>
    const result = clearUnread(before, 'new', '2025-01-01T00:00:00.000Z')
    expect(result['new']!.seenAt).toBe('2025-01-01T00:00:00.000Z')
    expect(result['new']!.unread).toBe(0)
  })
})

describe('useSessionActivityStream', () => {
  it('tracks per-session activity and clears unread for the focused session', async () => {
    const c = fakeClient()
    const { result, rerender } = renderHook(({ sid }: { sid: string | null }) => useSessionActivityStream(sid, c), { initialProps: { sid: null as string | null } })
    // An entry arrives for s1 while no session is focused → unread=1.
    await act(async () => { c.pushActivity('s1', { kind: 'entry-at', timestamp: 't1' }) })
    expect(result.current.sessions['s1']!.unread).toBe(1)
    // Now focus s1 → unread clears.
    rerender({ sid: 's1' })
    expect(result.current.sessions['s1']!.unread).toBe(0)
    // Another entry arrives for s1 while focused → unread stays 0.
    await act(async () => { c.pushActivity('s1', { kind: 'entry-at', timestamp: 't2' }) })
    expect(result.current.sessions['s1']!.unread).toBe(0)
    expect(result.current.sessions['s1']!.lastEntryAt).toBe('t2')
  })

  it('hydrates thinking state from the lists snapshot thinkingSessionIds', async () => {
    const c = fakeClient()
    const { result, rerender } = renderHook(
      ({ ids }: { ids: string[] }) => useSessionActivityStream(null, c, ids),
      { initialProps: { ids: [] as string[] } },
    )
    // No thinking set yet → no state.
    expect(Object.keys(result.current.sessions)).toHaveLength(0)
    // A lists snapshot arrives reporting s1 + s2 are mid-turn → hydrate.
    rerender({ ids: ['s1', 's2'] })
    expect(result.current.sessions['s1']!.harness).toBe('thinking')
    expect(result.current.sessions['s2']!.harness).toBe('thinking')
    // A live harness-status event wins over the hydration seed (s1 goes
    // idle); the seed never overrides a definitive live event.
    await act(async () => { c.pushActivity('s1', { kind: 'harness-status', status: 'idle' }) })
    expect(result.current.sessions['s1']!.harness).toBe('idle')
    // Re-running the same hydration does NOT re-seed s1 (it stays idle,
    // not thinking) — the seed only fills null/missing harness fields.
    rerender({ ids: ['s1', 's2'] })
    expect(result.current.sessions['s1']!.harness).toBe('idle')
    expect(result.current.sessions['s2']!.harness).toBe('thinking')
  })

  it('thinking → idle on a NON-focused session bumps unread (the reply is unseen)', async () => {
    const c = fakeClient()
    const { result } = renderHook(({ sid }: { sid: string | null }) => useSessionActivityStream(sid, c), { initialProps: { sid: 'focused-session' } })
    // A different session s1 starts thinking.
    await act(async () => { c.pushActivity('s1', { kind: 'harness-status', status: 'thinking' }) })
    expect(result.current.sessions['s1']!.harness).toBe('thinking')
    expect(result.current.sessions['s1']!.unread).toBe(0)
    // Thinking finishes → the tab transitions to idle-unread (the new reply
    // landed and the user hasn't seen it because they're focused elsewhere).
    await act(async () => { c.pushActivity('s1', { kind: 'harness-status', status: 'idle' }) })
    expect(result.current.sessions['s1']!.harness).toBe('idle')
    expect(result.current.sessions['s1']!.unread).toBe(1)
    expect(result.current.sessions['s1']!.lastEntryAt).not.toBeNull()
  })

  it('thinking → idle on the FOCUSED session does NOT bump unread (the user is watching)', async () => {
    const c = fakeClient()
    const { result } = renderHook(({ sid }: { sid: string | null }) => useSessionActivityStream(sid, c), { initialProps: { sid: 's1' } })
    await act(async () => { c.pushActivity('s1', { kind: 'harness-status', status: 'thinking' }) })
    // Thinking finishes while the user is focused on s1 → unread stays 0.
    await act(async () => { c.pushActivity('s1', { kind: 'harness-status', status: 'idle' }) })
    expect(result.current.sessions['s1']!.harness).toBe('idle')
    expect(result.current.sessions['s1']!.unread).toBe(0)
  })

  it('tracks tool-call activity and clears it on idle', async () => {
    const c = fakeClient()
    const { result } = renderHook(({ sid }: { sid: string | null }) => useSessionActivityStream(sid, c), { initialProps: { sid: 's1' } })
    await act(async () => { c.pushActivity('s1', { kind: 'harness-status', status: 'thinking' }) })
    await act(async () => { c.pushActivity('s1', { kind: 'tool-call', tool: 'SHELL_EXEC', input: '{"command":"make lint"}' }) })
    expect(result.current.sessions['s1']!.toolCall).toEqual({ tool: 'SHELL_EXEC', input: '{"command":"make lint"}' })
    await act(async () => { c.pushActivity('s1', { kind: 'harness-status', status: 'idle' }) })
    expect(result.current.sessions['s1']!.toolCall).toBeNull()
  })
})

// ── Window-derived pagination (scroll-to-top regression) ─────────────────
//
// The reported bug: after a couple of backward pages the server said
// hasMore:false, the client stored it, and "Scroll to top" fell back to
// scrolling the loaded slice. The window extent is now derived from
// per-chunk facts, and the backend reports correct facts for every page.

describe('useTranscriptStream window-derived pagination', () => {
  const stubSeed = (entries: TranscriptEntry[], hasMore: boolean, totalCount: number) =>
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url.includes('/pending-questions')) {
        return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      return new Response(JSON.stringify(entries), {
        status: 200,
        headers: {
          'Content-Type': 'application/json',
          'X-Has-More': hasMore ? 'true' : 'false',
          'X-Total-Count': String(totalCount),
        },
      })
    }))

  it('keeps hasMore true across partial backward pages and clears it at the final page', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    stubSeed([makeEntry('e-950', 't950')], true, 1000)
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    expect(result.current.hasMore).toBe(true)

    await act(async () => { result.current.loadOlder() })
    expect(c.requestEntriesCalls[0]!.before).toBe('e-950')

    // The fixed backend returns a full page and says there is more.
    await act(async () => {
      c.pushEntriesChunk('s1', {
        entries: [makeEntry('e-900', 't900')],
        hasMore: true,
        totalCount: 1000,
        requestBefore: 'e-950',
      })
    })
    expect(result.current.hasMore).toBe(true)

    // The final page: entries 0.. arrived, nothing before them.
    await act(async () => {
      c.pushEntriesChunk('s1', {
        entries: [makeEntry('e-0', 't0')],
        hasMore: false,
        totalCount: 1000,
        requestBefore: 'e-900',
      })
    })
    expect(result.current.hasMore).toBe(false)
    expect(result.current.isViewingLatest).toBe(true) // the seed was the tail

    // No further requests once the start is reached.
    const before = c.requestEntriesCalls.length
    await act(async () => { result.current.loadOlder() })
    expect(c.requestEntriesCalls.length).toBe(before)
    vi.unstubAllGlobals()
  })

  it('restores the derived flags on a cache hit after switching away and back', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    stubSeed([makeEntry('e-5', 't5')], true, 10)
    const { result, rerender } = renderHook(
      ({ sid }: { sid: string | null }) => useTranscriptStream(sid, c),
      { initialProps: { sid: 's1' as string | null } },
    )
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    expect(result.current.hasMore).toBe(true)
    expect(result.current.isViewingLatest).toBe(true)

    await act(async () => { c.pushEntry(makeEntry('e-6', 't6')) })
    expect(result.current.entries).toHaveLength(2)

    rerender({ sid: 's2' })
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    rerender({ sid: 's1' })
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })

    expect(result.current.entries.map((e) => e.id)).toEqual(['e-5', 'e-6'])
    expect(result.current.hasMore).toBe(true)
    expect(result.current.isViewingLatest).toBe(true)
    expect(result.current.loadingMore).toBe(false)
    vi.unstubAllGlobals()
  })

  it('leaves the window untouched on an error frame and clears loadingMore', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    stubSeed([makeEntry('e-5', 't5')], true, 10)
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    expect(result.current.hasMore).toBe(true)

    await act(async () => { result.current.loadOlder() })
    expect(result.current.loadingMore).toBe(true)

    await act(async () => {
      c.pushEntriesChunk('s1', {
        entries: [],
        hasMore: undefined as unknown as boolean,
        requestBefore: 'e-5',
      })
    })
    expect(result.current.hasMore).toBe(true)
    expect(result.current.loadingMore).toBe(false)
    vi.unstubAllGlobals()
  })

  it('reports whether loadLatest/loadFromBeginning changed state', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    stubSeed([makeEntry('e-5', 't5')], true, 100)
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })

    // The pinned tail is the current entries → no re-render will happen.
    expect(result.current.loadLatest()).toBe('unchanged')

    // Jump to the beginning (WS request), then back to the pinned tail.
    expect(result.current.loadFromBeginning()).toBe('requested')
    await act(async () => {
      c.pushEntriesChunk('s1', {
        entries: [makeEntry('e-0', 't0')],
        hasMore: true,
        totalCount: 100,
        requestBefore: '__beginning__',
      })
    })
    expect(result.current.isViewingLatest).toBe(false)
    await act(async () => {
      expect(result.current.loadLatest()).toBe('applied')
    })
    expect(result.current.isViewingLatest).toBe(true)
    vi.unstubAllGlobals()
  })

  it('restores a beginning-only window on a cache hit', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    stubSeed([makeEntry('e-5', 't5')], true, 100)
    const { result, rerender } = renderHook(
      ({ sid }: { sid: string | null }) => useTranscriptStream(sid, c),
      { initialProps: { sid: 's1' as string | null } },
    )
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    await act(async () => { result.current.loadFromBeginning() })
    await act(async () => {
      c.pushEntriesChunk('s1', {
        entries: [makeEntry('e-0', 't0')],
        hasMore: true,
        totalCount: 100,
        requestBefore: '__beginning__',
      })
    })
    expect(result.current.hasMore).toBe(false)
    expect(result.current.isViewingLatest).toBe(false)

    rerender({ sid: 's2' })
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    rerender({ sid: 's1' })
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })

    expect(result.current.hasMore).toBe(false)
    expect(result.current.isViewingLatest).toBe(false)
    vi.unstubAllGlobals()
  })

  it('clears loadingMore when the stream disconnects', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    stubSeed([makeEntry('e-5', 't5')], true, 10)
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    await act(async () => { result.current.loadOlder() })
    expect(result.current.loadingMore).toBe(true)
    await act(async () => { c.setStatus('reconnecting') })
    expect(result.current.loadingMore).toBe(false)
    vi.unstubAllGlobals()
  })

  it('reports requested when no pinned tail exists and unavailable without a session', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    stubSeed([makeEntry('e-5', 't5')], true, 10)
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    // Drop the cache (and its pins) while the view keeps its entries.
    _resetDataCacheForTests()
    expect(result.current.loadLatest()).toBe('requested')

    const noSession = renderHook(() => useTranscriptStream(null, c))
    expect(noSession.result.current.loadFromBeginning()).toBe('unavailable')
    expect(noSession.result.current.loadLatest()).toBe('unavailable')
    vi.unstubAllGlobals()
  })

  it('clears loadingMore when a chunk for another session arrives', async () => {
    _resetDataCacheForTests()
    const c = fakeClient()
    stubSeed([makeEntry('e-5', 't5')], true, 10)
    const { result } = renderHook(() => useTranscriptStream('s1', c))
    await act(async () => { await new Promise((r) => setTimeout(r, 10)) })
    await act(async () => { result.current.loadOlder() })
    expect(result.current.loadingMore).toBe(true)

    await act(async () => {
      c.pushEntriesChunk('s2', {
        entries: [makeEntry('x-1', 't1')],
        hasMore: false,
        totalCount: 1,
        requestBefore: 'e-5',
      })
    })
    expect(result.current.loadingMore).toBe(false)
    // s1's window is untouched.
    expect(result.current.hasMore).toBe(true)
    vi.unstubAllGlobals()
  })
})
