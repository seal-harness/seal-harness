/**
 * Where messages stand in the transcript: yours at the right edge of the
 * reading column, the agent's at the left, as in a conversation window.
 * Measured in a real browser, because this is a layout the stylesheet
 * decides, not the components.
 */
import { afterEach, expect, it } from 'vitest'
import { page } from 'vitest/browser'
import { cleanup, render } from '@testing-library/react'
import type { MessageRow as Row } from '../../core/transcript/messages'
import { MessageRow } from './MessageRow'
import '../../styles/fonts.css'
import '../../styles/seal.css'
import '../../styles/app.css'

const at = '2026-11-30T14:02:00Z'

/** A message; `from` picks the side it should stand on. */
const message = (key: string, from: 'you' | 'agent', text: string): Row => ({
  kind: 'message', key, entry: key, from, sender: from === 'you' ? 'You' : null, at, model: null, tokens: null, text, streaming: false,
})

const SHORT = message('m1', 'you', 'Are the tests green?')
const LONG = message('m2', 'you', 'A longer message from you that runs on for long enough to fill the reading column and wrap onto several lines of text.')
const REPLY = message('m3', 'agent', 'Yes, all of them pass.')

const ROWS = { display: 'flex', flexDirection: 'column', gap: 20 } as const

/** The transcript as the session page builds it: a scrolling column of rows. */
function mount(rows: readonly Row[]) {
  render(
    <div className="seal-app seal seal-light" style={{ height: '100vh', display: 'flex', flexDirection: 'column' }}>
      <div className="tarea">
        <section className="transcript" aria-label="Messages">
          <div style={ROWS}>
            {rows.map((row) => <MessageRow key={row.key} row={row} agent="seal-coder" />)}
          </div>
        </section>
      </div>
    </div>,
  )
}

afterEach(cleanup)

const box = (sel: string) => document.querySelector<HTMLElement>(sel)!.getBoundingClientRect()
const row = (key: string) => document.querySelector<HTMLElement>(`[data-scroll-key="${key}"]`)!.getBoundingClientRect()
/** The box the rows are laid out in. */
const column = () => box('.transcript > div')
/** How far a row's right edge is from the right edge of the column the rows are laid out in. */
const gapOnTheRight = (key: string) => column().right - row(key).right

it("your message stands at the right edge of the transcript, and the agent's at the left", async () => {
  await page.viewport(1280, 800)
  mount([SHORT, REPLY])

  // Yours is flush with the right edge of the reading column, give or take rounding.
  expect(gapOnTheRight('m1')).toBeLessThanOrEqual(1)
  // The agent's is where it always was: at the left edge.
  expect(row('m3').left - column().left).toBeLessThanOrEqual(1)
  // And yours is clear of it, not merely as wide as it.
  expect(row('m1').left).toBeGreaterThan(row('m3').right + 200)
})

it('your message still reads left to right: only the block moves, not the text', async () => {
  await page.viewport(1280, 800)
  mount([SHORT])
  const paragraph = document.querySelector<HTMLElement>('[data-scroll-key="m1"] p')!
  expect(getComputedStyle(paragraph).textAlign).not.toBe('right')
  expect(getComputedStyle(paragraph).textAlign).not.toBe('end')
  // The text starts at the block's own left edge, as any other message's does.
  expect(paragraph.getBoundingClientRect().left - row('m1').left).toBeLessThanOrEqual(1)
  // A short message does not stretch across the column: it hugs its own text.
  expect(row('m1').width).toBeLessThan(720)
})

it("a long message takes the reading column's width and stays flush right, in a narrow window too", async () => {
  for (const [width, height] of [[1280, 800], [700, 900]] as const) {
    await page.viewport(width, height)
    mount([LONG, REPLY])
    expect(gapOnTheRight('m2')).toBeLessThanOrEqual(1)
    // Never wider than the design's reading column of 720 px.
    expect(row('m2').width).toBeLessThanOrEqual(720)
    // It still has room, and the agent's message did not move off the left edge.
    expect(row('m2').width).toBeGreaterThan(column().width / 2)
    expect(row('m3').left - column().left).toBeLessThanOrEqual(1)
    cleanup()
  }
})

it('a short message stays at the right edge on a narrow screen too', async () => {
  for (const width of [1280, 700, 390]) {
    await page.viewport(width, 800)
    mount([SHORT, REPLY])
    expect(gapOnTheRight('m1')).toBeLessThanOrEqual(1)
    expect(row('m3').left - column().left).toBeLessThanOrEqual(1)
    // It hugs its own words rather than filling the column.
    expect(row('m1').width).toBeLessThan(row('m3').width)
    cleanup()
  }
})

it('neither side pushes the page sideways, however long a line of text is', async () => {
  await page.viewport(700, 900)
  const url = message('m4', 'you', `Look at https://example.com/${'a-very-long-unbroken-segment'.repeat(8)}`)
  mount([url, REPLY])
  const scroller = document.querySelector<HTMLElement>('.transcript')!
  expect(scroller.scrollWidth).toBeLessThanOrEqual(scroller.clientWidth + 1)
  expect(gapOnTheRight('m4')).toBeLessThanOrEqual(1)
})
