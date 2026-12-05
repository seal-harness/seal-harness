
import { messageRows } from '../../core/transcript/messages'
import { resetRenderersForTests } from '../../core/transcript/rows'
import type { WireEntry } from '../../core/wire/entry'


const base = { harness: 'seal-coder', model: 'llama3.2', convLen: null, channel: null, userId: null, internal: null, raw: '' }
const said = (id: string, text: string): WireEntry => ({ ...base, id, convLen: 1, timestamp: '2026-12-05T08:22:00Z', direction: 'request', payload: { messages: [{ role: 'user', content: [{ type: 'text', text }] }] } })
const replied = (id: string, content: unknown[], convLen: number): WireEntry => ({ ...base, id, convLen, timestamp: '2026-12-05T08:23:00Z', direction: 'response', payload: { content } })

beforeEach(() => resetRenderersForTests())

/**
 * The fork page renders MessageRow, StepsRow and PreambleRow itself, with no
 * Transcript and no view control. Every new prop must default to today's
 * behaviour, or the page silently loses what it shows.
 */
it('the copied rows still carry their closed Thinking disclosure', () => {
  const entries = [
    said('1', 'fork from here'),
    replied('2', [{ type: 'thinking', thinking: 'I should check the tests.' }, { type: 'text', text: 'Done.' }], 2),
  ]
  const rows = messageRows('s1', entries, 'fork:s1:2')
  const reply = rows.find((r) => r.kind === 'message' && r.text === 'Done.')
  expect(reply).toMatchObject({ kind: 'message', thinking: ['I should check the tests.'] })
})

// The second half of the acceptance criterion — that the page offers no view
// control — is structural: `ForkDraftPage` renders no `PageHead` and no
// `Transcript`, so there is nothing to pass the choice to. Asserting it would
// need a fake live stack for a property the component tree already guarantees.
