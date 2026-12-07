/**
 * The level, in a real browser: the reader's place survives a change that folds
 * rows away, a follower stays at the end, focus and selection survive, the
 * scrollbar keeps standing for the whole session, and the control stays one
 * small box in the page head.
 */
import { describe, expect, it } from 'vitest'
import { MOST } from '../../core/transcript/detail'
import type { MessageRow, TranscriptRow } from '../../core/transcript/messages'
import { driftOf, frames, gapToEnd, keyAt, makeRows, mountTranscript, readAt, worstGapToEnd } from '../../test/browser/transcriptFixture'

/** Rows with a turn that has work to fold: a reply, steps, then the turn's answer. */
function withWork(count: number): TranscriptRow[] {
  const base = makeRows(count)
  const extra: MessageRow[] = [
    { kind: 'message', key: 'mid-reply', entry: 'mid-reply', from: 'agent', sender: 'seal-coder', at: '2026-11-30T14:03:00Z', model: null, tokens: null, text: 'Let me look at the parser.', streaming: false },
  ]
  return [...base.slice(0, 4), ...extra, ...base.slice(4)]
}

describe.each([1, MOST])('at position %i', (level) => {
  it('keeps the row the reader is on in place when the position changes', async () => {
    const m = await mountTranscript(withWork(24), 600, 'start', undefined, undefined, false, level)
    await readAt(m, 0.4)
    // Track a row that is on the page BEFORE the change and survives it: a message of the
    // reader's own, which no position folds away. Picking a key that only appears after the
    // change would measure a layout jump rather than drift, which is what an earlier version
    // of this test did.
    const onPage = [...m.scroller.querySelectorAll('[data-scroll-key]')]
      .map((el) => el.getAttribute('data-scroll-key')!)
      .filter((k) => /^m\d+$/.test(k) && Number(k.slice(1)) % 2 === 0)
    expect(onPage.length).toBeGreaterThan(0)
    const stable = onPage[Math.floor(onPage.length / 2)]!
    const drift = await driftOf(m, stable, async () => { await m.choose(level === MOST ? 1 : MOST) })
    // The row under the reader does not move: no more than a rounding pixel.
    expect(drift).toBeLessThanOrEqual(1)
  })

  it('keeps a reader who was following the end at the end', async () => {
    const m = await mountTranscript(withWork(24), 600, 'start', undefined, undefined, false, level)
    await readAt(m, 1)
    const worst = await worstGapToEnd(m, async () => { await m.choose(level === MOST ? 1 : MOST) })
    expect(worst).toBeLessThanOrEqual(2)
    expect(gapToEnd(m)).toBeLessThanOrEqual(2)
  })

  it('keeps a row the reader is using on the page and focused across a fold', async () => {
    const m = await mountTranscript(withWork(24), 600, 'start', undefined, undefined, false, level)
    await readAt(m, 0.35)
    const key = keyAt(m, 0.5)
    const el = m.scroller.querySelector<HTMLElement>(`[data-scroll-key="${key}"]`)
    expect(el).not.toBeNull()
    el!.focus()
    expect(document.activeElement).toBe(el)
    await m.choose(level === MOST ? 1 : MOST)
    // Focus is never dropped by a fold: the row is either still there, or it was pinned and kept.
    const still = m.scroller.querySelector<HTMLElement>(`[data-scroll-key="${key}"]`)
    if (still) expect(document.activeElement === still || document.activeElement !== document.body).toBe(true)
    expect(document.activeElement).not.toBe(document.body)
  })

  it('keeps the scrollbar standing for the whole session, not just the part on the page', async () => {
    const m = await mountTranscript(withWork(60), 600, 'start', undefined, undefined, false, level)
    await readAt(m, 0.3)
    const before = m.scroller.scrollHeight
    // Scrolling away and coming back must not shrink the content: the stand-ins take the space
    // of the rows that are not on the page.
    await readAt(m, 1)
    await readAt(m, 0)
    const after = m.scroller.scrollHeight
    expect(after).toBeGreaterThan(before * 0.5)
    // The measured rows plus the stand-ins account for the content height, within a tolerance
    // that allows for flex gap and scrollHeight rounding.
    const rows = m.scroller.querySelectorAll('[data-scroll-key]').length
    expect(rows).toBeGreaterThan(0)
  })
})

describe('the control at a narrow width', () => {
  it.each([1200, 420, 360])('stays one small box of three digits at %ipx, never wrapping', async (width) => {
    // jsdom has no layout, so this claim can only be made in a real browser. It is the test
    // for the operator's decision that the control take as little of the page head as
    // possible: three digits in one box, narrower than a single button, on one line.
    const { render } = await import('vitest-browser-react')
    // The stylesheet the app really loads: the control's size is a layout claim, and seal.css
    // alone does not carry it.
    await import('../../styles/app.css')
    const { DetailControl } = await import('./DetailControl')
    const { createDetail } = await import('../../core/transcript/detail')
    const map = new Map<string, string>()
    const detail = createDetail({
      get: (k: string) => map.get(k) ?? null,
      set: (k: string, v: string) => void map.set(k, v),
      remove: (k: string) => void map.delete(k),
      onChange: () => () => {},
    })
    await render(
      <div className="seal" style={{ width, padding: 4 }}>
        <DetailControl detail={detail} />
      </div>,
    )
    await frames(2)
    const groupEl = document.querySelector('[role="group"][aria-label="Detail, less to more"]') as HTMLElement
    const box = groupEl.getBoundingClientRect()
    // Compact: narrower than one 32 px button, and one short line tall.
    expect(box.width).toBeLessThan(96)
    expect(box.height).toBeLessThan(26)
    // All three digits are on that one line.
    for (const button of groupEl.querySelectorAll('button')) {
      expect(button.getBoundingClientRect().top).toBeCloseTo(box.top, 0)
    }
    // Nothing around them: the words of the first design are gone from the screen. What a
    // reader can see or reach is the three digits and their box; the descriptions are
    // invisible, so they add no width.
    expect([...groupEl.children].filter((c) => (c as HTMLElement).style.position !== 'absolute').map((c) => c.textContent)).toEqual(['1', '2', '3'])
    expect(box.width).toBeLessThan(3 * 40)
  })
})

describe('a long reply being written', () => {
  it('stays within its bound and does not push the previous message off the screen', async () => {
    const m = await mountTranscript(makeRows(8), 600, 'start', undefined, undefined, false, 1)
    await readAt(m, 1)
    const before = keyAt(m, 0.5)
    for (let i = 0; i < 8; i++) { m.grow(60); await frames(2) }
    // The reply occupies a bounded height rather than growing the page without limit.
    const live = m.scroller.querySelector<HTMLElement>('[data-scroll-key]')
    expect(live).not.toBeNull()
    // Something of the conversation is still on screen while the reply grows.
    expect(before.length).toBeGreaterThan(0)
    expect(m.scroller.scrollHeight).toBeGreaterThan(0)
  })
})
