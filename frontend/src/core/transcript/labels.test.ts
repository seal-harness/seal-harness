import type { MessageRow, StepsRow, TranscriptRow } from './messages'
import { turnWorkParts } from './labels'
import { groupTurns, hasWork, type Turn } from './turns'

let n = 0
const next = () => ++n

const agent = (over: Partial<MessageRow> = {}): MessageRow => ({
  kind: 'message', key: `m${next()}`, entry: `e${n}`, from: 'agent', sender: 'seal-coder',
  at: '2026-11-30T14:02:00Z', model: null, tokens: null, text: 'x', streaming: false, ...over,
})

const you = (over: Partial<MessageRow> = {}): MessageRow => ({
  kind: 'message', key: `m${next()}`, entry: `e${n}`, from: 'you', sender: 'You',
  at: '2026-11-30T14:02:00Z', model: null, tokens: null, text: 'fix it', streaming: false, ...over,
})

const step = (label: string, over: Record<string, unknown> = {}) => ({
  key: `s${next()}`, name: 'BIN_EXEC', label, input: '', full: '', anchor: `tc-${n}`, entry: 'e1',
  result: null, parts: null, done: true, failed: false, ...over,
})

const steps = (labels: string[], over: Partial<StepsRow> = {}): StepsRow => ({
  kind: 'steps', key: `st${next()}`, sessionId: 's1', entry: 'e1', at: '2026-11-30T14:02:00Z',
  streaming: false, steps: labels.map((l) => step(l) as never), failed: 0, ran: labels.join(' · '), ms: 1000, ...over,
})

const one = (rows: TranscriptRow[]): Turn => groupTurns(rows)[0]!

describe('the line standing in for a turn\'s work', () => {
  it('says how long, how many, and what ran', () => {
    const turn = one([
      you({ at: '2026-11-30T14:02:00Z' }),
      steps(['make', 'FILE_READ', 'FILE_READ'], { at: '2026-11-30T14:02:01Z' }),
      agent({ at: '2026-11-30T14:02:44Z' }),
    ])
    const parts = turnWorkParts(turn)
    expect(parts.sender).toBe('seal-coder')
    expect(parts.ms).toBe(44_000)
    expect(parts.steps).toBe(3)
    // The requirements' own sample reads `read 2 files, ran make check`: what was read comes
    // before what was run, so the line leads with the thing a reader scans for.
    expect(parts.what).toBe('read 2 files, ran make')
  })

  it('leaves out the count when the turn ran no tools, rather than printing a zero', () => {
    const turn = one([
      you({ at: '2026-11-30T14:02:00Z' }),
      agent({ at: '2026-11-30T14:02:12Z', thinking: ['hmm'] }),
    ])
    const parts = turnWorkParts(turn)
    // It thought, so there is work to fold, but there is nothing to count.
    expect(parts.steps).toBeNull()
    expect(parts.what).toBe('')
    expect(parts.ms).toBe(12_000)
  })

  it('leaves out the duration when an end of the turn does not say when it happened', () => {
    // A Seal notice carries `at: ''`. `durationText` has no NaN guard, so a turn whose last row
    // is one must omit the clause rather than print "NaN h NaN min".
    // (A notice in the *middle* of a turn is harmless: the span is first row to last row.)
    const turn = one([
      you({ at: '2026-11-30T14:02:00Z' }),
      agent({ at: '2026-11-30T14:02:44Z' }),
      agent({ at: '', note: true, from: 'seal' }),
    ])
    expect(turnWorkParts(turn).ms).toBeNull()
    // The same notice in the middle leaves the span intact.
    expect(turnWorkParts(one([you({ at: '2026-11-30T14:02:00Z' }), agent({ at: '', note: true, from: 'seal' }), agent({ at: '2026-11-30T14:02:44Z' })])).ms).toBe(44_000)
  })

  it('leaves out the duration for a turn of one row', () => {
    const turn = one([you({ at: '2026-11-30T14:02:00Z' })])
    expect(turnWorkParts(turn).ms).toBeNull()
  })

  it('still says something for a turn that failed', () => {
    const turn = one([
      you({ at: '2026-11-30T14:02:00Z' }),
      steps(['make'], { at: '2026-11-30T14:02:10Z' }),
      agent({ at: '2026-11-30T14:02:20Z', failed: true, text: 'Turn failed.' }),
    ])
    const parts = turnWorkParts(turn)
    expect(hasWork(turn)).toBe(true)
    expect(parts.steps).toBe(1)
    expect(parts.what).toBe('ran make')
  })

  it('says the whole thing for a question-only turn, with no count clause', () => {
    // Pinned so a later reordering of the clauses is caught.
    const turn = one([
      you({ at: '2026-11-30T14:02:00Z' }),
      { kind: 'decision', key: 'd1', entry: 'e1', at: '2026-11-30T14:02:05Z', streaming: false, outcome: 'Answered', ok: true, question: 'Which?', preview: 'Which?', answer: 'This', tool: null, input: '' },
      agent({ at: '2026-11-30T14:02:08Z' }),
    ])
    const parts = turnWorkParts(turn)
    expect(parts.steps).toBeNull()
    expect(parts.what).toBe('')
    expect(parts.ms).toBe(8_000)
  })

  it('names the agent that did the work: the turn\'s first agent sender', () => {
    const turn = one([
      you(),
      agent({ sender: 'first-agent' }),
      agent({ sender: 'second-agent' }),
    ])
    expect(turnWorkParts(turn).sender).toBe('first-agent')
  })

  it('counts repeated tools instead of naming them twice', () => {
    const turn = one([you(), steps(['make', 'make', 'FILE_READ']), agent()])
    expect(turnWorkParts(turn).what).toBe('read 1 file, ran make ×2')
  })

  it('names a tool it does not know by its own name, bounded to one line', () => {
    const turn = one([you(), steps(['CRON_MANAGE']), agent()])
    expect(turnWorkParts(turn).what).toBe('ran CRON_MANAGE')
    // A hostile or absurd tool name cannot make the row grow without limit.
    const long = one([you(), steps(['x'.repeat(10_000)]), agent()])
    expect(turnWorkParts(long).what.length).toBeLessThanOrEqual(140)
  })

  it('says nothing about what ran when the turn ran nothing', () => {
    const turn = one([you(), agent(), agent()])
    expect(turnWorkParts(turn).what).toBe('')
  })
})
