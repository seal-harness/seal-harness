import { stepOf } from './steps'
import type { Step } from './steps'
import { turnWorkParts } from './labels'
import { groupTurns } from './turns'
import type { MessageRow, StepsRow, TranscriptRow } from './messages'
import type { Call } from './tools'

const SECRET = 'sk-ant-SENTINEL-do-not-leak-0000'

const msg = (from: 'you' | 'agent', at: string): MessageRow => ({
  kind: 'message', key: `${from}-${at}`, entry: at, from, sender: from === 'you' ? 'You' : 'seal-coder',
  at, model: null, tokens: null, text: 'x', streaming: false,
})

const call = (name: string, input: unknown): Call => ({ id: `tu-${name}`, name, input, entry: 'e1', at: '2026-11-30T14:02:01Z' })

const stepsRow = (steps: Step[]): StepsRow => ({
  kind: 'steps', key: 'st1', sessionId: 's1', entry: 'e1', at: '2026-11-30T14:02:01Z',
  streaming: false, steps, failed: 0, ran: steps.map((s) => s.label).join(' · '), ms: 1000, machine: null,
})

const turnOf = (steps: Step[]) =>
  groupTurns([
    msg('you', '2026-11-30T14:02:00Z'),
    stepsRow(steps),
    msg('agent', '2026-11-30T14:02:44Z'),
  ] as TranscriptRow[])[0]!

describe('a tool that handles secrets', () => {
  it('contributes its name and nothing from its input, through the gate `steps.ts` already applies', () => {
    // This is a SHAPE GUARD: `HIDDEN` is applied inside `stepOf`, so what is pinned here is the
    // boundary `labels.ts` relies on — that a `Step` made for SECRET_MANAGE carries no input.
    const step = stepOf(call('SECRET_MANAGE', { action: 'put', name: 'gh', value: SECRET }), undefined)
    expect(step.label).toBe('SECRET_MANAGE')
    expect(step.input).toBe('')
    expect(step.full).toBe('')
    expect(step.parts).toBeNull()
    // Nothing from the call's input survives into the step at all.
    expect(JSON.stringify(step)).not.toContain(SECRET)
  })

  it('lets nothing from its input reach the turn\'s summary line', () => {
    const step = stepOf(call('SECRET_MANAGE', { action: 'put', name: 'gh', value: SECRET }), undefined)
    const parts = turnWorkParts(turnOf([step]))
    // A positive check, not an absence: the tool is named, and the secret is not in the line.
    expect(parts.what).toContain('SECRET_MANAGE')
    expect(parts.what).not.toContain(SECRET)
    expect(JSON.stringify(parts)).not.toContain(SECRET)
  })

  it('does the same for the whole composed line, however it is later spelled', () => {
    const step = stepOf(call('SECRET_MANAGE', { action: 'put', name: 'gh', value: SECRET }), undefined)
    const parts = turnWorkParts(turnOf([step, ...Array.from({ length: 5 }, () => step)]))
    expect(JSON.stringify(parts)).not.toContain('SENTINEL')
  })
})
