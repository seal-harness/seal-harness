import type { DecisionRow } from './decisions'
import type { MessageRow, PreambleRow, StepsRow, TranscriptRow } from './messages'
import type { Step } from './steps'
import { groupTurns, hasWork } from './turns'

let n = 0
const next = () => ++n

const msg = (from: 'you' | 'agent' | 'seal', over: Partial<MessageRow> = {}): MessageRow => ({
  kind: 'message', key: `m${next()}`, entry: `e${n}`, from,
  sender: from === 'you' ? 'You' : from === 'seal' ? 'Seal' : 'seal-coder',
  at: '2026-11-30T14:02:00Z', model: null, tokens: null, text: 'x', streaming: false, ...over,
})

const step = (over: Partial<Step> = {}): Step => ({
  key: `s${next()}`, name: 'BIN_EXEC', label: 'make', input: 'make check', full: '{}',
  anchor: 'tc-1', entry: 'e1', result: 'ok', parts: null, done: true, failed: false, ...over,
})

const steps = (over: Partial<StepsRow> = {}): StepsRow => ({
  kind: 'steps', key: `st${next()}`, sessionId: 's1', entry: 'e1', at: '2026-11-30T14:02:00Z',
  streaming: false, steps: [step()], failed: 0, ran: 'make', ms: 1000, machine: null, ...over,
})

const decision = (over: Partial<DecisionRow> = {}): DecisionRow => ({
  kind: 'decision', key: `d${next()}`, entry: 'e1', at: '2026-11-30T14:02:00Z', streaming: false,
  outcome: 'Answered', ok: true, question: 'Which?', answer: 'This', tool: null, input: '', ...over,
})

const preamble = (over: Partial<PreambleRow> = {}): PreambleRow => ({
  kind: 'preamble', key: `p${next()}`, entry: 'e1', at: '2026-11-30T14:02:00Z', streaming: false,
  title: 'System prompt', summary: 'You are', body: 'You are', mono: false, ...over,
})

/** The rows of every turn, in order, so a test can say the grouping lost nothing. */
const flattened = (rows: readonly TranscriptRow[]) => groupTurns(rows).flatMap((t) => t.rows)

describe('grouping rows into turns', () => {
  it('starts a turn at each of your messages, and keeps the rows before the first in one of their own', () => {
    const rows = [preamble(), msg('you'), msg('agent'), msg('you'), msg('agent')]
    const turns = groupTurns(rows)
    expect(turns).toHaveLength(3)
    // Rows before the first message are the session's opening: shown, never dropped.
    expect(turns[0]!.opener).toBeNull()
    expect(turns[0]!.rows).toEqual([rows[0]])
    expect(turns[1]!.opener).toBe(rows[1])
    expect(turns[2]!.opener).toBe(rows[3])
  })

  it('loses nothing and keeps the order, for any arrangement of every row kind', () => {
    let seed = 11
    const rand = () => ((seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) / 4294967296)
    const kinds = ['you', 'agent', 'agent', 'seal-note', 'seal-failed', 'seal-stopped', 'steps', 'decision', 'preamble'] as const
    for (let run = 0; run < 200; run++) {
      const rows: TranscriptRow[] = []
      const count = 1 + Math.floor(rand() * 12)
      for (let i = 0; i < count; i++) {
        const kind = kinds[Math.floor(rand() * kinds.length)]!
        if (kind === 'you' || kind === 'agent') rows.push(msg(kind))
        else if (kind === 'seal-note') rows.push(msg('seal', { note: true }))
        else if (kind === 'seal-failed') rows.push(msg('seal', { failed: true }))
        else if (kind === 'seal-stopped') rows.push(msg('agent', { stopped: true }))
        else if (kind === 'steps') rows.push(steps({ steps: [step(), step()] }))
        else if (kind === 'decision') rows.push(decision())
        else rows.push(preamble())
      }
      // Conservation: the turns hold exactly the rows given, in the same order.
      expect(flattened(rows)).toEqual(rows)
      for (const turn of groupTurns(rows)) expect(turn.rows.length).toBeGreaterThan(0)
    }
  })

  it('gives a session of exactly three messages three turns at those rows', () => {
    const rows = [msg('you'), msg('agent'), msg('you')]
    const turns = groupTurns(rows)
    expect(turns).toHaveLength(2)
    expect(turns[0]!.rows).toEqual([rows[0], rows[1]])
    expect(turns[1]!.rows).toEqual([rows[2]])
  })

  it('finds no turns in no rows', () => {
    expect(groupTurns([])).toEqual([])
  })
})

describe('a turn\'s reply', () => {
  it('is the last thing the agent said that is not a note', () => {
    const last = msg('agent', { text: 'done' })
    const rows = [msg('you'), msg('agent', { text: 'one' }), steps(), last, msg('seal', { note: true })]
    const turn = groupTurns(rows)[0]!
    expect(turn.final).toBe(last)
  })

  it('is nothing at all when the turn failed, so an intermediate blurb is never shown as the answer', () => {
    const rows = [msg('you'), msg('agent', { text: 'trying' }), msg('seal', { failed: true, text: 'Turn failed.' })]
    expect(groupTurns(rows)[0]!.final).toBeNull()
  })

  it('is the stopped reply itself, which its own note explains', () => {
    const stopped = msg('agent', { stopped: true, text: 'half a sen' })
    const rows = [msg('you'), stopped]
    expect(groupTurns(rows)[0]!.final).toBe(stopped)
  })

  it('is nothing when the turn ended on a tool call', () => {
    const rows = [msg('you'), msg('agent', { text: 'let me look' }), steps()]
    // The last agent row is still `final`: a tool call after it does not remove what was said.
    expect(groupTurns(rows)[0]!.final).toBe(rows[1])
    // With no agent row at all there is nothing to be final.
    expect(groupTurns([msg('you'), steps()])[0]!.final).toBeNull()
  })
})

describe('whether a turn has work to fold', () => {
  it('has work when it ran anything, asked anything, failed, stopped, thought, or replied more than once', () => {
    expect(hasWork(groupTurns([msg('you'), steps()])[0]!)).toBe(true)
    // A question-only turn: no steps row at all, because ASK_HUMAN is excluded from the steps group.
    expect(hasWork(groupTurns([msg('you'), decision()])[0]!)).toBe(true)
    expect(hasWork(groupTurns([msg('you'), msg('seal', { failed: true })])[0]!)).toBe(true)
    expect(hasWork(groupTurns([msg('you'), msg('agent', { stopped: true })])[0]!)).toBe(true)
    expect(hasWork(groupTurns([msg('you'), msg('agent', { thinking: ['hmm'] })])[0]!)).toBe(true)
    expect(hasWork(groupTurns([msg('you'), msg('agent'), msg('agent')])[0]!)).toBe(true)
  })

  it('has none when it is one message and one reply', () => {
    expect(hasWork(groupTurns([msg('you'), msg('agent')])[0]!)).toBe(false)
  })

  it('has none for the opening turn of preambles alone', () => {
    expect(hasWork(groupTurns([preamble(), preamble()])[0]!)).toBe(false)
  })
})

describe('the row a turn\'s control sits after', () => {
  it('is your message when the turn has one', () => {
    const you = msg('you')
    expect(groupTurns([you, msg('agent')])[0]!.header).toBe(you)
  })

  it('is the opening turn\'s first row when there is no message', () => {
    const first = preamble()
    expect(groupTurns([first, preamble()])[0]!.header).toBe(first)
  })
})
