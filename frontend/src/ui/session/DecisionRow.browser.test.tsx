/**
 * Where an answer stands in the transcript. The answer was written by the
 * person, so it stands at the right edge — the same edge their own messages
 * stand at, the far edge of the reading column, not the edge of the 720 px
 * block the question is asked in. Measured in a real browser, because this is
 * a layout the stylesheet decides, not the component.
 */
import { afterEach, expect, it } from 'vitest'
import { page } from 'vitest/browser'
import { cleanup, render } from '@testing-library/react'
import type { ReactNode } from 'react'
import type { DecisionRow as DRow, MessageRow as MRow } from '../../core/transcript/messages'
import { DecisionRow } from './DecisionRow'
import { MessageRow } from './MessageRow'
import '../../styles/fonts.css'
import '../../styles/seal.css'
import '../../styles/app.css'

const at = '2026-11-30T14:02:00Z'

const asked = (answer: string | null): DRow => ({
  kind: 'decision', key: 'd1', entry: '1', at, streaming: false,
  outcome: answer === null ? 'Not answered' : 'Answered', ok: answer !== null,
  question: 'Which colour should the badge be?', answer, tool: null, input: '',
})

/** A message of the reader's own: the edge an answer is measured against. */
const YOURS: MRow = {
  kind: 'message', key: 'm1', entry: 'm1', from: 'you', sender: 'You', genericSender: true,
  at, model: null, tokens: null, text: 'Blue, please.', streaming: false,
}

const ROWS = { display: 'flex', flexDirection: 'column', gap: 20 } as const

/** The transcript as the session page builds it: a scrolling column of rows. */
function mount(rows: readonly ReactNode[]) {
  render(
    <div className="seal-app seal seal-light" style={{ height: '100vh', display: 'flex', flexDirection: 'column' }}>
      <div className="tarea">
        <section className="transcript" aria-label="Messages">
          <div style={ROWS}>{rows}</div>
        </section>
      </div>
    </div>,
  )
}

afterEach(cleanup)

const box = (sel: string) => document.querySelector<HTMLElement>(sel)!.getBoundingClientRect()
/** The box the rows are laid out in. */
const column = () => box('.transcript > div')
const answer = () => box('[aria-label="Your answer"]')
/** How far the answer's right edge is from the right edge of the column. */
const gapOnTheRight = () => column().right - answer().right

const LONG = 'Blue.\n\nAnd then a second paragraph that would take several lines to read on its own, long enough to fill the reading column.'

it('the answer stands as far right as the reader\'s own message, not at the edge of the question', async () => {
  await page.viewport(1280, 800)
  mount([<DecisionRow key="d" row={asked('Blue.')} detail={3} />, <MessageRow key="m" row={YOURS} agent="seal-coder" />])

  // The reader's own message sets the edge: flush with the right of the reading column.
  expect(column().right - box('[data-scroll-key="m1"]').right).toBeLessThanOrEqual(1)
  // The answer is on that same edge, to within rounding.
  expect(gapOnTheRight()).toBeLessThanOrEqual(1)
  expect(Math.abs(answer().right - box('[data-scroll-key="m1"]').right)).toBeLessThanOrEqual(1)
})

it('a long answer and a one-line preview both reach that edge, in a narrow window too', async () => {
  for (const [width, height] of [[1280, 800], [700, 900], [390, 800]] as const) {
    await page.viewport(width, height)
    for (const detail of [1, 3]) {
      mount([<DecisionRow key="d" row={asked(LONG)} detail={detail} />, <MessageRow key="m" row={YOURS} agent="seal-coder" />])
      expect(gapOnTheRight()).toBeLessThanOrEqual(1)
      // It never takes more than the reading column.
      expect(answer().width).toBeLessThanOrEqual(column().width + 1)
      cleanup()
    }
  }
})

it('the question keeps the left and the reading column: it does not widen to reach the answer', async () => {
  await page.viewport(1280, 800)
  mount([<DecisionRow key="d" row={asked('Blue.')} detail={3} />, <MessageRow key="m" row={YOURS} agent="seal-coder" />])
  const question = document.querySelector<HTMLElement>('[data-scroll-key="d1"] .msg-body')!
  expect(question.getBoundingClientRect().left - column().left).toBeLessThanOrEqual(1)
  expect(question.getBoundingClientRect().width).toBeLessThanOrEqual(720)
})

it('a question closed without an answer still puts its block on that edge', async () => {
  await page.viewport(1280, 800)
  mount([<DecisionRow key="d" row={asked(null)} detail={1} />, <MessageRow key="m" row={YOURS} agent="seal-coder" />])
  expect(gapOnTheRight()).toBeLessThanOrEqual(1)
})

it('neither the question nor the answer pushes the page sideways', async () => {
  await page.viewport(390, 800)
  mount([<DecisionRow key="d" row={asked(`Look at https://example.com/${'a-very-long-unbroken-segment'.repeat(8)}`)} detail={3} />, <MessageRow key="m" row={YOURS} agent="seal-coder" />])
  const scroller = document.querySelector<HTMLElement>('.transcript')!
  expect(scroller.scrollWidth).toBeLessThanOrEqual(scroller.clientWidth + 1)
  expect(gapOnTheRight()).toBeLessThanOrEqual(1)
})
