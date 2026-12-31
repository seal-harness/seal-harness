import type { Frame } from '../wire/stream'
import type { Ports } from '../ports'
import type { Subagent } from '../api/subagents'
import { group, nest, openAgentsPanel, tally } from './panel'

const row = (over: Partial<Subagent> = {}): Subagent => ({
  agent: 'seal-coder',
  provider: 'ollama-cloud',
  model: 'glm-5',
  childSession: 'c',
  parentSession: 'p',
  depth: 1,
  state: 'done',
  startedAt: '2026-12-14T14:00:00Z',
  endedAt: null,
  cause: null,
  activity: null,
  transcript: 'available',
  ...over,
})

describe('tally', () => {
  it('counts each word into its bucket', () => {
    const t = tally([
      row({ state: 'running' }),
      row({ state: 'starting' }),
      row({ state: 'done' }),
      row({ state: 'failed' }),
    ])
    expect([t.running, t.done, t.failed, t.unknown]).toEqual([2, 1, 1, 0])
  })

  it('counts the operator Stop as failed, per the frozen three-counter rule', () => {
    const t = tally([row({ state: 'stopped' })])
    expect(t.failed).toBe(1)
    // Tracked separately so taking the design's fourth-figure decision is a
    // change to presentation, not to the count.
    expect(t.stopped).toBe(1)
  })

  it('counts a row with no state as unknown, and in no bucket', () => {
    const t = tally([row({ state: null })])
    expect([t.running, t.done, t.failed, t.unknown]).toEqual([0, 0, 0, 1])
  })

  it('always satisfies counters + unknown = rows', () => {
    const all: Subagent[] = [
      row({ state: 'running' }), row({ state: 'starting' }), row({ state: 'done' }),
      row({ state: 'failed' }), row({ state: 'stopped' }), row({ state: null }),
      row({ state: null }),
    ]
    const t = tally(all)
    expect(t.running + t.done + t.failed + t.unknown).toBe(all.length)
  })
})

describe('group', () => {
  it('puts starting and running together, everything else finished', () => {
    const g = group([
      row({ childSession: 'a', state: 'starting' }),
      row({ childSession: 'b', state: 'running' }),
      row({ childSession: 'c', state: 'done' }),
      row({ childSession: 'd', state: null }),
    ])
    expect(g.running.map((r) => r.childSession)).toEqual(['a', 'b'])
    expect(g.finished.map((r) => r.childSession)).toEqual(['c', 'd'])
  })

  it('orders most recently started first within each group', () => {
    const g = group([
      row({ childSession: 'old', state: 'done', startedAt: '2026-12-14T10:00:00Z' }),
      row({ childSession: 'new', state: 'done', startedAt: '2026-12-14T12:00:00Z' }),
    ])
    expect(g.finished.map((r) => r.childSession)).toEqual(['new', 'old'])
  })
})

describe('nest', () => {
  it('places a child under the agent that started it', () => {
    const roots = nest([
      row({ childSession: 'p1', parentSession: 'root', depth: 1 }),
      row({ childSession: 'k1', parentSession: 'p1', depth: 2 }),
      row({ childSession: 'k2', parentSession: 'p1', depth: 2 }),
    ])
    expect(roots).toHaveLength(1)
    expect(roots[0]!.row.childSession).toBe('p1')
    expect(roots[0]!.children.map((c) => c.row.childSession)).toEqual(['k1', 'k2'])
  })

  it('shows a row whose parent is absent at the top level rather than dropping it', () => {
    // A truncated list, or a parent whose record was never written.
    const roots = nest([row({ childSession: 'orphan', parentSession: 'gone', depth: 2 })])
    expect(roots.map((r) => r.row.childSession)).toEqual(['orphan'])
  })

  it('keeps siblings of different parents apart', () => {
    const roots = nest([
      row({ childSession: 'a', parentSession: 'root' }),
      row({ childSession: 'b', parentSession: 'root' }),
      row({ childSession: 'a1', parentSession: 'a' }),
    ])
    expect(roots.map((r) => r.row.childSession)).toEqual(['a', 'b'])
    expect(roots[0]!.children.map((c) => c.row.childSession)).toEqual(['a1'])
    expect(roots[1]!.children).toEqual([])
  })
})

describe('openAgentsPanel', () => {
  const live = () => {
    let fn: (f: Frame) => void = () => {}
    return { onFrame: (f: (x: Frame) => void) => { fn = f; return () => {} }, emit: (f: Frame) => fn(f) }
  }

  const portsFor = (body: unknown) => {
    const calls: string[] = []
    const ports = {
      clock: { now: () => 0, setTimer: () => () => {} },
      http: async (req: { method: string; path: string }) => {
        calls.push(`${req.method} ${req.path}`)
        return { status: 200, body }
      },
    } as unknown as Ports
    return { calls, ports }
  }

  const settle = () => new Promise((r) => setTimeout(r, 0))

  it('loads the list and reports truncation', async () => {
    const { ports } = portsFor({ agents: [row()], truncated: true })
    const p = openAgentsPanel(ports, 's')
    await settle()
    const s = p.get()
    expect(s.phase).toBe('ready')
    if (s.phase === 'ready') {
      expect(s.truncated).toBe(true)
      expect(s.agents).toHaveLength(1)
    }
  })

  it('reports a failed read in words, not the gateway text', async () => {
    const ports = {
      clock: { now: () => 0, setTimer: () => () => {} },
      http: async () => ({ status: 500, body: { error: 'internal detail /root/.seal/x' } }),
    } as unknown as Ports
    const p = openAgentsPanel(ports, 's')
    await settle()
    const s = p.get()
    expect(s.phase).toBe('failed')
    if (s.phase === 'failed') expect(s.message).not.toContain('/root/.seal')
  })

  it('refetches when a subagent frame arrives, whatever its kind', async () => {
    const { calls, ports } = portsFor({ agents: [], truncated: false })
    const p = openAgentsPanel(ports, 's')
    await settle()
    const before = calls.length
    const l = live()
    const off = p.watch(l)
    l.emit({
      type: 'activity',
      sessionId: 'child-1',
      activity: { kind: 'subagent-settled' },
    } as unknown as Frame)
    await settle()
    expect(calls.length).toBe(before + 1)
    off()
  })

  it('ignores an unrelated activity frame', async () => {
    const { calls, ports } = portsFor({ agents: [], truncated: false })
    const p = openAgentsPanel(ports, 's')
    await settle()
    const before = calls.length
    const l = live()
    p.watch(l)
    l.emit({ type: 'activity', sessionId: 'other', activity: { kind: 'tool-call' } } as unknown as Frame)
    await settle()
    expect(calls.length).toBe(before)
  })

  it('re-reads the list after a stop, so the row shows its new state', async () => {
    const { calls, ports } = portsFor({ agents: [row({ state: 'running' })], truncated: false })
    const p = openAgentsPanel(ports, 's')
    await settle()
    const before = calls.length
    await p.stop('c')
    await settle()
    expect(calls).toContain('POST /api/sessions/s/subagents/c/stop')
    expect(calls.length).toBeGreaterThan(before)
  })
})
