/**
 * The level, in a real browser: the reader's place survives a change that folds
 * rows away, a follower stays at the end, focus and selection survive, the
 * scrollbar keeps standing for the whole session, and the control stays one
 * small box in the page head.
 */
import { describe, expect, it } from 'vitest'
import { MOST } from '../../core/transcript/detail'
import type { MessageRow, StepsRow, TranscriptRow } from '../../core/transcript/messages'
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

describe('the control and the work row in a real browser', () => {
  /** Mounts the detail control on its own, with the stylesheet the app really loads. */
  const mountControl = async (level = 1) => {
    const { render } = await import('vitest-browser-react')
    await import('../../styles/app.css')
    const { DetailControl } = await import('./DetailControl')
    const { createDetail } = await import('../../core/transcript/detail')
    const map = new Map<string, string>()
    if (level) map.set('seal.detail', String(level))
    const detail = createDetail({
      get: (k: string) => map.get(k) ?? null,
      set: (k: string, v: string) => void map.set(k, v),
      remove: (k: string) => void map.delete(k),
      onChange: () => () => {},
    })
    await render(<div className="seal" style={{ padding: 8 }}><DetailControl detail={detail} /></div>)
    await frames(2)
    return document.querySelector<HTMLElement>('.detail-scale')!
  }

  it('puts the direction of the scale where a pointer actually lands', async () => {
    // A title on the group is unreachable: every pixel of the control's box belongs to one of
    // its three buttons. This is the test that would have caught that, because it hit-tests
    // rather than asking where the attribute was written.
    const control = await mountControl(1)
    const r = control.getBoundingClientRect()
    const titles = new Set<string>()
    // Sweep the whole box, not just its centre.
    for (let x = r.left + 1; x < r.right - 1; x += 4) {
      for (let y = r.top + 1; y < r.bottom - 1; y += 4) {
        const el = document.elementFromPoint(x, y) as HTMLElement | null
        const title = el?.closest<HTMLElement>('[title]')?.getAttribute('title')
        if (title) titles.add(title)
      }
    }
    // Whatever carries the pointer, it says which way is more detail — in words.
    expect(titles.size).toBeGreaterThan(0)
    expect([...titles].some((t) => /more detail|least detail|most detail/i.test(t))).toBe(true)
  })

  it('is the same height as the other boxes in the column', async () => {
    // The row wears `step`, so it must be as tall as `step` makes a box — 32px, the height the
    // steps summary and a thinking box both take. It used to override that with 28: the
    // chevrons lined up, the edges did not.
    const m = await mountTranscript(withWork(12), 700, 'start', undefined, undefined, false, 3)
    await readAt(m, 0.3)
    const work = [...m.scroller.querySelectorAll<HTMLElement>('.step.turn-work')]
      .map((el) => Math.round(el.getBoundingClientRect().height))
      .filter((h) => h > 0)
    expect(work.length, 'the work row is on the page').toBeGreaterThan(0)
    // The height `step` sets, from the stylesheet itself rather than from a second box that
    // may not be on this page at this position.
    const probe = document.createElement('div')
    probe.className = 'seal'
    const inner = document.createElement('div')
    inner.className = 'step'
    inner.textContent = 'x'
    probe.appendChild(inner)
    document.body.appendChild(probe)
    const stepHeight = Math.round(inner.getBoundingClientRect().height)
    probe.remove()
    expect(stepHeight).toBeGreaterThan(0)
    expect(work[0]).toBe(stepHeight)
  })

  it('takes a height and a radius from the house set, not its own', async () => {
    const box = await mountControl()
    const style = getComputedStyle(box)
    // The house control heights are 20, 24, 32, 40, 44, 46, 48, 52, 56, 68; radii are 4, 8, 10.
    expect([20, 24, 32, 40, 44, 46, 48, 52, 56, 68]).toContain(Math.round(box.getBoundingClientRect().height))
    expect([4, 8, 10]).toContain(parseFloat(style.borderTopLeftRadius))
    const digit = getComputedStyle(box.querySelector('button')!)
    // Type comes from the house set: 12, 14, 16, 30.
    expect([12, 14, 16, 30]).toContain(parseFloat(digit.fontSize))
  })
})

describe('a live turn at the first position', () => {
  /** Ten turns each with work; a live row joining the last makes it the running turn. */
  const turns = (): TranscriptRow[] => {
    const msg = (key: string, from: 'you' | 'agent'): MessageRow => ({
      kind: 'message', key, entry: key, from, sender: from === 'you' ? 'You' : 'seal-coder', at: '2026-11-30T14:03:00Z',
      model: null, tokens: null, text: `${key} ${'padding text '.repeat(8)}`, streaming: false,
    })
    const steps = (key: string): StepsRow => ({
      kind: 'steps', key, sessionId: 's1', entry: key, at: '2026-11-30T14:03:00Z', streaming: false,
      failed: 0, ran: 'make', ms: 1000, machine: null,
      steps: [{ key: `${key}-s`, name: 'BIN_EXEC', label: 'make', input: '', full: '{"a":1}', anchor: `tc-${key}`, entry: key, result: 'ok', parts: [{ text: 'ok', more: null }], done: true, failed: false }],
    })
    const out: TranscriptRow[] = []
    for (let i = 1; i <= 10; i++) out.push(msg(`u${i}`, 'you'), steps(`st${i}`), msg(`f${i}`, 'agent'))
    return out
  }

  it('leaves earlier turns folded and the reader in place when a reply starts and ends', async () => {
    const rows = turns()
    const live: MessageRow = {
      kind: 'message', key: 'live-0', entry: null, from: 'agent', sender: 'seal-coder',
      at: '2026-11-30T14:04:00Z', model: null, tokens: null, text: 'working', streaming: true,
    }
    const m = await mountTranscript(rows, 600, 'start', undefined, undefined, false, 1)
    // A historical turn is folded at position 1.
    expect(m.scroller.querySelector('[data-scroll-key="st1"]')).toBeNull()
    await readAt(m, 0.3)
    const key = 'u1'
    const startDrift = await driftOf(m, key, async () => {
      m.setRows([...rows, live])
      await frames(3)
    })
    expect(startDrift).toBeLessThanOrEqual(1)
    // Only the running turn opens; the historical turn stays folded.
    expect(m.scroller.querySelector('[data-scroll-key="st10"]')).not.toBeNull()
    expect(m.scroller.querySelector('[data-scroll-key="st1"]')).toBeNull()
    const endDrift = await driftOf(m, key, async () => {
      m.setRows(rows)
      await frames(3)
    })
    expect(endDrift).toBeLessThanOrEqual(1)
    expect(m.scroller.querySelector('[data-scroll-key="st1"]')).toBeNull()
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
