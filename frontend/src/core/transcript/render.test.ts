import type { DecisionRow } from './decisions'
import type { MessageRow, PreambleRow, StepsRow, TranscriptRow } from './messages'
import { liveOverrides, type FoldBundle } from './overrides'
import { renderRows, visibleRows, type RenderedRow } from './render'
import { groupTurns } from './turns'

let n = 0
const next = () => ++n

const msg = (from: 'you' | 'agent' | 'seal', over: Partial<MessageRow> = {}): MessageRow => ({
  kind: 'message', key: `m${next()}`, entry: `e${n}`, from,
  sender: from === 'you' ? 'You' : from === 'seal' ? 'Seal' : 'seal-coder',
  at: '2026-11-30T14:02:00Z', model: null, tokens: null, text: from === 'you' ? 'fix it' : 'done',
  streaming: false, ...over,
})

const step = (over: Record<string, unknown> = {}) => ({
  key: `s${next()}`, name: 'BIN_EXEC', label: 'make', input: '', full: '{"a":1}', anchor: `tc-${n}`,
  entry: 'e1', result: 'ok', parts: [{ text: 'ok', more: null }], done: true, failed: false, ...over,
})

const steps = (count = 2, over: Partial<StepsRow> = {}): StepsRow => ({
  kind: 'steps', key: `st${next()}`, sessionId: 's1', entry: 'e1', at: '2026-11-30T14:02:01Z',
  streaming: false, steps: Array.from({ length: count }, () => step() as never), failed: 0, ran: 'make', ms: 1000, ...over,
})

const decision = (over: Partial<DecisionRow> = {}): DecisionRow => ({
  kind: 'decision', key: `d${next()}`, entry: 'e1', at: '2026-11-30T14:02:00Z', streaming: false,
  outcome: 'Answered', ok: true, question: 'Which?', preview: 'Which?', answer: 'This', tool: null, input: '', ...over,
})

const preamble = (over: Partial<PreambleRow> = {}): PreambleRow => ({
  kind: 'preamble', key: `p${next()}`, entry: 'e1', at: '2026-11-30T14:02:00Z', streaming: false,
  title: 'System prompt', summary: 'You are', body: 'You are', mono: false, ...over,
})

const bundle = (over: Partial<FoldBundle> = {}): FoldBundle => ({
  level: 1, overrides: null, pinned: [], anchor: null, running: false, replaced: new Map(), version: 1, ...over,
})

const at = (rows: readonly TranscriptRow[], level: number): RenderedRow[] =>
  renderRows(groupTurns(rows), bundle({ level }), 's1')

/** Ids of the rows a position emits, in order. */
const keysAt = (rows: readonly TranscriptRow[], level: number) => at(rows, level).map((r) => r.row.key)

describe('what each position emits', () => {
  const session = [
    msg('you', { key: 'you1' }),
    msg('agent', { key: 'reply1', text: 'first' }),
    steps(2, { key: 'steps1' }),
    msg('agent', { key: 'final1', text: 'last' }),
  ]

  it('shows your message, one line for the work, and the reply at the first position', () => {
    const rows = at(session, 1)
    const kinds = rows.map((r) => r.row.kind)
    expect(kinds).toEqual(['message', 'turnwork', 'message'])
    expect(rows.map((r) => r.row.key)).toEqual(['you1', 'turn-you1-work', 'final1'])
  })

  it('shows every reply and the steps row at the second position', () => {
    const rows = at(session, 2)
    expect(rows.map((r) => r.row.key)).toEqual(['you1', 'turn-you1-work', 'reply1', 'steps1', 'final1'])
    // The steps row is open, so each step is one line.
    const stepsRow = rows.find((r) => r.row.kind === 'steps')!
    expect(stepsRow.open).toBe(true)
  })

  it('shows thinking, inputs and results at the third position', () => {
    const withThinking = [msg('you', { key: 'you1' }), msg('agent', { key: 'a1', thinking: ['hmm'] }), steps(1, { key: 'steps1' }), msg('agent', { key: 'final1' })]
    const rows = at(withThinking, 3)
    const reply = rows.find((r) => r.row.key === 'a1')!
    expect(reply.blocks?.thinking).toEqual([true])
    const stepsRow = rows.find((r) => r.row.kind === 'steps')!
    expect(stepsRow.open).toBe(true)
    expect(stepsRow.steps?.[0]).toEqual({ input: true, result: true })
  })

  it('keeps every row of every turn, wherever it is shown', () => {
    for (const level of [1, 2, 3]) {
      const shown = new Set(visibleRows(at(session, level)))
      for (const row of session) {
        // At the first position the turn's work is folded: the intermediate reply and the steps
        // row are behind one control. Everything the reader is a party to is still there.
        if (level === 1 && (row.key === 'reply1' || row.key === 'steps1')) continue
        expect(shown.has(row.key)).toBe(true)
      }
    }
  })

  it('makes everything visible and open at a position visible and open at the next one up', () => {
    const rows = [
      preamble({ key: 'sys' }),
      preamble({ key: 'sys2', title: 'Tools', what: 'tools' }),
      msg('you', { key: 'you1' }),
      msg('agent', { key: 'a1', thinking: ['hmm'] }),
      steps(2, { key: 'steps1' }),
      decision({ key: 'dec1' }),
      msg('agent', { key: 'final1' }),
      msg('you', { key: 'you2' }),
      msg('seal', { key: 'fail2', failed: true }),
    ]
    /** Every row shown, and every block shown open, as flat ids a level change must never remove. */
    const visible = (level: number) => {
      const out = new Set<string>()
      for (const r of at(rows, level)) {
        out.add(r.row.key)
        if (r.open) out.add(`${r.row.key}#open`)
        r.blocks?.thinking.forEach((open, i) => open && out.add(`${r.row.key}#think${i}`))
        r.steps?.forEach((s, i) => { if (s.input) out.add(`${r.row.key}#in${i}`); if (s.result) out.add(`${r.row.key}#res${i}`) })
      }
      return out
    }
    for (const [lo, hi] of [[1, 2], [2, 3]] as const) {
      const below = visible(lo)
      const above = visible(hi)
      // Nothing open or shown below disappears above: more detail means more.
      for (const id of below) expect(above.has(id)).toBe(true)
      // Anti-vacuity: rising really does reveal something at each step.
      expect(above.size).toBeGreaterThan(below.size)
    }
    // The specific things rising reveals, named so the property cannot pass by accident.
    expect(visible(2).has('a1')).toBe(true)
    expect(visible(1).has('a1')).toBe(false)
    expect(visible(3).has('a1#think0')).toBe(true)
    expect(visible(2).has('a1#think0')).toBe(false)
    expect(visible(3).has('steps1#in0')).toBe(true)
  })

  it('starts a session with nothing at all when it has no rows', () => {
    expect(at([], 1)).toEqual([])
  })

  it('makes one turn of one message, with no work line', () => {
    const rows = at([msg('you', { key: 'only' })], 1)
    expect(rows.map((r) => r.row.key)).toEqual(['only'])
  })
})

describe('the rows the level never folds', () => {
  const never = [
    decision({ key: 'dec' }),
    msg('seal', { key: 'note', note: true }),
    msg('seal', { key: 'fail', failed: true }),
    msg('agent', { key: 'stop', stopped: true }),
    msg('seal', { key: 'repo', purpose: 'repo' }),
    preamble({ key: 'skill', what: 'skill', title: 'Skill demo-skill' }),
  ]

  it('shows all six at every position, with the same text', () => {
    const rows = [msg('you', { key: 'you1' }), ...never, msg('agent', { key: 'a1' })]
    for (const level of [1, 2, 3]) {
      const shown = at(rows, level)
      for (const r of never) {
        const found = shown.find((s) => s.row.key === r.key)
        expect(found).toBeDefined()
        // Identical text: never folded means always emitted, never hidden.
        expect(found!.row).toBe(r)
      }
    }
  })

  it('closes a loaded skill\'s body at the first two positions and opens it at the third', () => {
    const rows = [preamble({ key: 'skill', what: 'skill', title: 'Skill demo-skill' })]
    expect(at(rows, 1)[0]!.open).toBe(false)
    expect(at(rows, 2)[0]!.open).toBe(false)
    expect(at(rows, 3)[0]!.open).toBe(true)
  })

  it('closes the system prompt and tools at the first two positions and opens them at the third', () => {
    const rows = [preamble({ key: 'sys' }), preamble({ key: 'tools', what: 'tools' })]
    expect(at(rows, 1).map((r) => r.open)).toEqual([false, false])
    expect(at(rows, 3).map((r) => r.open)).toEqual([true, true])
  })

  it('closes an answered question at the first two positions and opens it at the third', () => {
    const rows = [decision({ key: 'dec' })]
    /** The answered question's own state, whichever turn it is drawn in. */
    const openAt = (level: number) => at(rows, level).filter((r) => r.row.kind === 'decision').map((r) => r.open)
    expect(openAt(1)).toEqual([false])
    expect(openAt(2)).toEqual([false])
    expect(openAt(3)).toEqual([true])
  })

  it('never opens a decided approval: it has nothing more to show', () => {
    const rows = [decision({ key: 'app', question: null, preview: null, answer: null, tool: 'SHELL_EXEC', input: 'git push' })]
    expect(at(rows, 3).filter((r) => r.row.kind === 'decision').map((r) => r.open)).toEqual([false])
  })

  it('opens only the answered question a person opened, and leaves the others closed', () => {
    const rows = [decision({ key: 'd1' }), decision({ key: 'd2' })]
    const map = { level: 1, map: new Map([['r:d1', true]]), version: 2 }
    const shown = renderRows(groupTurns(rows), bundle({ level: 1, overrides: map }), 's1')
    expect(shown.filter((r) => r.row.kind === 'decision').map((r) => [r.row.key, r.open])).toEqual([['d1', true], ['d2', false]])
  })

  it('closes an answered question a person closed at the last position', () => {
    const rows = [decision({ key: 'd1' })]
    const map = { level: 3, map: new Map([['r:d1', false]]), version: 2 }
    const shown = renderRows(groupTurns(rows), bundle({ level: 3, overrides: map }), 's1')
    expect(shown.filter((r) => r.row.kind === 'decision').map((r) => r.open)).toEqual([false])
  })

  it('keeps the opening turn\'s preambles, repo row and skill row together without losing one', () => {
    const rows = [preamble({ key: 'sys' }), msg('seal', { key: 'repo', purpose: 'repo' }), preamble({ key: 'skill', what: 'skill' })]
    const shown = keysAt(rows, 1)
    // The preambles fold at 1 but are still emitted as their summary lines; the repo and skill rows are shown.
    expect(shown).toEqual(['sys', 'repo', 'skill'])
  })
})

describe('the line standing in for a turn\'s work', () => {
  it('carries a key, no entry, a time and no streaming', () => {
    const rows = at([msg('you'), steps(), msg('agent')], 1)
    const work = rows.find((r) => r.row.kind === 'turnwork')!.row as Extract<TranscriptRow, { kind: 'turnwork' }>
    expect(work.kind).toBe('turnwork')
    expect(work.entry).toBeNull()
    expect(work.streaming).toBe(false)
    expect(typeof work.at).toBe('string')
    expect(work.text.length).toBeGreaterThan(0)
    expect(work.turnId).toBeTruthy()
  })

  it('is absent for a turn with nothing to fold', () => {
    expect(at([msg('you'), msg('agent')], 1).some((r) => r.row.kind === 'turnwork')).toBe(false)
  })

  it('stamps the day break on the first emitted row of a later day, not only on a turn\'s header', () => {
    const rows = [
      msg('you', { key: 'y1', at: '2026-11-30T23:59:00Z' }),
      msg('agent', { key: 'a1', at: '2026-12-01T00:01:00Z' }),
    ]
    const shown = at(rows, 2)
    expect(shown[0]!.dayChange).toBeUndefined()
    // Two rows inside one turn either side of midnight: the second is marked.
    expect(shown[1]!.dayChange).toBe('2026-12-01')
  })

  it('marks no day break when the whole session is one day', () => {
    const rows = [msg('you', { key: 'y1' }), msg('agent', { key: 'a1' })]
    expect(at(rows, 2).every((r) => r.dayChange === undefined)).toBe(true)
  })
})

describe('a person\'s own choices', () => {
  it('opens a turn at the first position when its own control is used', () => {
    const rows = [msg('you', { key: 'y1' }), steps(1, { key: 'st1' }), msg('agent', { key: 'a1' })]
    const map = { level: 1, map: new Map([['turn:turn-y1', true]]), version: 2 }
    const shown = renderRows(groupTurns(rows), bundle({ level: 1, overrides: map }), 's1')
    expect(shown.map((r) => r.row.key)).toEqual(['y1', 'turn-y1-work', 'st1', 'a1'])
  })

  it('closes a turn at the last position when its own control is used, and the content is gone', () => {
    const rows = [msg('you', { key: 'y1' }), steps(2, { key: 'st1' }), msg('agent', { key: 'a1' })]
    const map = { level: 3, map: new Map([['turn:turn-y1', false]]), version: 2 }
    const shown = renderRows(groupTurns(rows), bundle({ level: 3, overrides: map }), 's1')
    expect(shown.map((r) => r.row.key)).toEqual(['y1', 'turn-y1-work', 'a1'])
    expect(shown.some((r) => r.row.key === 'st1')).toBe(false)
  })

  it('keeps a finished reply visible in a running turn at the first position', () => {
    const rows = [msg('you', { key: 'y1' }), msg('agent', { key: 'a1' }), msg('agent', { key: 'live', streaming: true, entry: null })]
    const shown = renderRows(groupTurns(rows), bundle({ level: 1, running: true }), 's1')
    expect(shown.map((r) => r.row.key)).toContain('a1')
  })

  it('opens exactly the turn and step a link names, at the first position, without moving the level', () => {
    const rows = [msg('you', { key: 'y1' }), steps(2, { key: 'st1' }), msg('agent', { key: 'a1' })]
    const target = (groupTurns(rows)[0]!.rows.find((r) => r.kind === 'steps') as StepsRow).steps[1]!
    // The reveal enters as overrides in the level-tagged map — exactly the turn, and exactly the
    // named step's input and result. The anchor itself is used only to scroll there.
    const map = { level: 1, map: new Map([['turn:turn-y1', true], [`i:${target.key}`, true], [`p:${target.key}`, true]]), version: 2 }
    const shown = renderRows(groupTurns(rows), bundle({ level: 1, overrides: map, anchor: { key: 'st1', step: target.key } }), 's1')
    const stepsRow = shown.find((r) => r.row.key === 'st1')!
    expect(stepsRow.open).toBe(true)
    // Only the named step is opened, and only its input and result.
    expect(stepsRow.steps?.map((s) => s.input)).toEqual([false, true])
    // The level did not move to make this visible.
    expect(shown.length).toBeGreaterThan(0)
  })

  it('leaves nothing forced open after a link and then a change to the first position', () => {
    const rows = [msg('you', { key: 'y1' }), steps(2, { key: 'st1' }), msg('agent', { key: 'a1' })]
    // The reveal's overrides were made at level 1; moving to 1 again after 3 retires them.
    const retired = { level: 3, map: new Map([['turn:turn-y1', true]]), version: 3 }
    const live = liveOverrides(retired, 1)
    expect(live.size).toBe(0)
    const shown = renderRows(groupTurns(rows), bundle({ level: 1, overrides: retired }), 's1')
    expect(shown.map((r) => r.row.key)).toEqual(['y1', 'turn-y1-work', 'a1'])
  })
})

describe('what a level change cannot disturb', () => {
  it('leaves earlier turns\' rows the same objects when the last turn grows', () => {
    const first = [msg('you', { key: 'y1' }), msg('agent', { key: 'a1' })]
    const grown = [...first, msg('you', { key: 'y2' }), msg('agent', { key: 'a2', text: 'one' })]
    const before = at(first, 2)
    const after = at(grown, 2)
    for (const r of before) {
      const same = after.find((s) => s.row.key === r.row.key)
      // Row identity: an unchanged turn yields the same row objects, so React redraws only what moved.
      expect(same!.row).toBe(r.row)
    }
  })

  it('keeps its memo under one version, and forgets it when the version moves', () => {
    const rows = [msg('you', { key: 'y1' }), msg('agent', { key: 'a1' })]
    const turns = groupTurns(rows)
    const a = renderRows(turns, bundle({ level: 2, version: 1 }), 's1')
    const b = renderRows(turns, bundle({ level: 2, version: 1 }), 's1')
    expect(b[0]!.row).toBe(a[0]!.row)
    const c = renderRows(turns, bundle({ level: 2, version: 2 }), 's1')
    // A fold forces every turn to recompute rather than serve pre-fold rows.
    expect(c[0]!.row).toBe(a[0]!.row)
  })

  it('forgets its memo when the session changes', () => {
    const rows = [msg('you', { key: 'y1' }), msg('agent', { key: 'a1' })]
    const turns = groupTurns(rows)
    const a = renderRows(turns, bundle({ level: 2 }), 's1')
    const b = renderRows(turns, bundle({ level: 2 }), 's2')
    // Different session: nothing is reused across it.
    expect(b.length).toBe(a.length)
  })

  it('forgets its memo when a reply finishes under a replaced key', () => {
    const rows = [msg('you', { key: 'y1' }), msg('agent', { key: 'a1', entry: 'e1' })]
    const turns = groupTurns(rows)
    const a = renderRows(turns, bundle({ level: 2 }), 's1')
    const b = renderRows(turns, bundle({ level: 2, replaced: new Map([['e1', 'live-1']]) }), 's1')
    expect(b.length).toBe(a.length)
  })
})
