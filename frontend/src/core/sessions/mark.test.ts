import type { Result } from '../api/client'
import type { HttpRequest, Ports } from '../ports'
import { setMark } from '../api/sessions'
import { lists, type Lists, type SessionInfo } from '../wire/session'
import { applyMarks, createMark, createMarkRegistry, MARK_LABELS, shownMark } from './mark'

const s = (id: string, mark: SessionInfo['mark'] = 'active'): SessionInfo => ({
  id, agent: null, model: 'm', runtime: 'session:x', channel: null, channelUserId: null,
  repoUrl: null, description: null, autoSummary: null, firstMessageSnippet: null,
  createdAt: '2026-11-30T10:00:00Z', lastActive: '2026-11-30T10:00:00Z',
  tokensUsed: null, tokensTotal: null, lastEntryId: null, lastEntryAt: null, mark,
})

const empty = (rows: SessionInfo[] = []): Lists => ({
  tabSessions: rows, recentSessions: [], archivedSessions: [],
  workingSessionIds: [], needsYouSessionIds: [],
})

function setup() {
  const calls: string[] = []
  let finish!: (r: Result<unknown>) => void
  const mark = createMark((to) => { calls.push(to); return new Promise((r) => (finish = r)) })
  return { mark, calls, finish: (r: Result<unknown>) => finish(r) }
}
const tick = () => new Promise((r) => setTimeout(r))

// The assertion that distinguishes this from createArchive: the row leaves
// Active tabs at `pending`, not only once Seal answers.
it('shows the chosen mark while the request is still in flight, and after it lands', async () => {
  const { mark, calls, finish } = setup()
  expect(mark.shown('active')).toBe('active')
  void mark.set('done')
  expect(mark.get().phase).toBe('pending')
  expect(mark.shown('active')).toBe('done')
  finish({ ok: true, value: { ok: true } })
  await tick()
  expect(mark.get().phase).toBe('done')
  expect(mark.shown('active')).toBe('done')
  mark.listed('done')
  expect(mark.get().phase).toBe('idle')
  expect(mark.shown('done')).toBe('done')
  expect(calls).toEqual(['done'])
})

it('a refusal, a failure or a lost answer reverts to the listed mark', async () => {
  for (const kind of ['refused', 'failed', 'unknown'] as const) {
    const { mark, finish } = setup()
    const r = mark.set('done')
    finish({ ok: false, error: { kind, message: 'no' } })
    expect((await r).phase).toBe(kind)
    expect(mark.shown('active')).toBe('active')
    // A second attempt is accepted: only `pending` is refused locally.
    void mark.set('on_hold')
    finish({ ok: true, value: { ok: true } })
    await tick()
    expect(mark.shown('active')).toBe('on_hold')
  }
})

it('a second set while one is in flight issues one request', async () => {
  const { mark, calls, finish } = setup()
  const first = mark.set('done')
  const second = await mark.set('abandoned')
  expect(second.phase).toBe('pending')
  expect(calls).toEqual(['done'])
  finish({ ok: true, value: { ok: true } })
  expect((await first).phase).toBe('done')
})

it('applyMarks is identity when nothing is in flight, and replaces only the affected ids', async () => {
  const registry = createMarkRegistry(() => async () => ({ ok: true, value: {} }))
  const rows = [s('a'), s('b')]
  const before = empty(rows)
  expect(applyMarks(before, registry)).toBe(before)

  const p = registry.set('a', 'done')
  const after = applyMarks(before, registry)
  expect(after).not.toBe(before)
  expect(after.tabSessions.map((x) => x.mark)).toEqual(['done', 'active'])
  // The unaffected row is the same object: only what changed was copied.
  expect(after.tabSessions[1]).toBe(before.tabSessions[1])
  await p
})

it('applyMarks covers every list, not just the tab sessions', async () => {
  const registry = createMarkRegistry(() => async () => ({ ok: true, value: {} }))
  const l: Lists = { ...empty(), recentSessions: [s('r', 'done')], archivedSessions: [s('z', 'abandoned')] }
  void registry.set('z', 'done')
  const after = applyMarks(l, registry)
  expect(after.archivedSessions[0]!.mark).toBe('done')
  expect(after.recentSessions[0]!).toBe(l.recentSessions[0]!)
})

it('the registry creates a store on first set and prunes it once settled', async () => {
  const registry = createMarkRegistry(() => async () => ({ ok: true, value: {} }))
  expect(registry.size()).toBe(0)
  expect(registry.store('a').get().phase).toBe('idle')
  await registry.set('a', 'done')
  // Settled and reconciled: nothing is remembered.
  expect(registry.size()).toBe(0)
})

// A refused mark must not leak a store. `listed` only clears `done`, so an
// implementation that waited for `idle` would keep one store per session that
// ever had a refused change — the exact unbounded map the design warns about.
it('a refused mark does not leave a store behind', async () => {
  const registry = createMarkRegistry(() => async () => ({ ok: false, error: { kind: 'refused', status: 404, message: 'nope' } }))
  const state = await registry.set('a', 'done')
  expect(state.phase).toBe('refused')
  expect(registry.size()).toBe(0)
  // And the row draws the listed mark, not the refused one.
  expect(shownMark(s('a', 'active'), registry)).toBe('active')
})

it('shownMark reads the store, falling back to what the list says', () => {
  const registry = createMarkRegistry(() => async () => ({ ok: true, value: {} }))
  expect(shownMark(s('a', 'on_hold'), registry)).toBe('on_hold')
})

// Done-when 3: "each marked with its own label". Done and Abandoned differ
// ONLY in the label, so the label is the behaviour.
it('MARK_LABELS gives Done and Abandoned different words', () => {
  expect(MARK_LABELS.done).toBe('Done')
  expect(MARK_LABELS.abandoned).toBe('Abandoned')
  expect(MARK_LABELS.on_hold).toBe('On hold')
  expect(MARK_LABELS.done).not.toBe(MARK_LABELS.abandoned)
})

it('setMark issues one PUT to the session mark route, with the id encoded', async () => {
  const seen: string[] = []
  let body: unknown
  const ports = {
    clock: { now: () => 0, setTimer: () => () => {} },
    http: async (req: HttpRequest) => {
      seen.push(`${req.method} ${req.path}`)
      body = req.body
      return { status: 200, body: { ok: true } }
    },
  } as unknown as Ports
  await setMark(ports, 'a/b', 'on_hold')
  expect(seen).toEqual(['PUT /api/sessions/a%2Fb/mark'])
  expect(body).toEqual({ mark: 'on_hold' })
})

it('the wire decoder reads the four words, and absent or unknown reads active', () => {
  const decode = (v: unknown) => lists({ tabSessions: [v], recentSessions: [], archivedSessions: [], workingSessionIds: [], needsYouSessionIds: [] }).tabSessions[0]!.mark
  const base = { ...s('a') }
  for (const m of ['active', 'on_hold', 'done', 'abandoned'] as const) {
    expect(decode({ ...base, mark: m })).toBe(m)
  }
  const { mark: _omit, ...withoutMark } = { ...base, mark: 'done' as const }
  expect(decode(withoutMark)).toBe('active')
  expect(decode({ ...base, mark: 'resume' })).toBe('active')
})
