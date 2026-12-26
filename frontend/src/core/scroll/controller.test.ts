import { describe, expect, it } from 'vitest'
import { pickAnchor, type Box, type Layout } from './anchor'
import { createScrollController } from './controller'

const layout = (scrollTop: number, boxes: Box[], contentHeight = 5000): Layout => ({
  view: { scrollTop, viewHeight: 400, contentHeight },
  boxes,
})

describe('pickAnchor', () => {
  it('picks the innermost box at the top edge of the view', () => {
    const boxes = [
      { key: 'row', top: 100, height: 300 },
      { key: 'row.0', top: 101, height: 150 },
      { key: 'row.1', top: 251, height: 149 },
    ]
    expect(pickAnchor(boxes, 260)?.key).toBe('row.1')
  })

  it('falls back to the first box below the edge', () => {
    expect(pickAnchor([{ key: 'a', top: 50, height: 10 }, { key: 'b', top: 80, height: 10 }], 70)?.key).toBe('b')
  })
})

describe('scroll controller', () => {
  it('moves the position by as much as the anchor moved', () => {
    const c = createScrollController({ mode: 'reading' })
    c.record(layout(1000, [{ key: 'a', top: 900, height: 200 }]))
    expect(c.settle(layout(1000, [{ key: 'a', top: 1350, height: 200 }]))).toBe(1450)
  })

  it('keeps a scroll that happened after the anchor was recorded', () => {
    const c = createScrollController({ mode: 'reading' })
    c.record(layout(1000, [{ key: 'a', top: 900, height: 200 }]))
    expect(c.settle(layout(940, [{ key: 'a', top: 1100, height: 200 }]))).toBe(1140)
  })

  it('leaves the position alone when nothing above moved', () => {
    const c = createScrollController({ mode: 'reading' })
    c.record(layout(1000, [{ key: 'a', top: 900, height: 200 }]))
    expect(c.settle(layout(1000, [{ key: 'a', top: 900, height: 260 }]))).toBeNull()
  })
})

describe('when the anchor is removed', () => {
  it('the nearest surviving box stands in for it', () => {
    const c = createScrollController({ mode: 'reading' })
    c.record(
      layout(1000, [
        { key: 'a', top: 950, height: 100 },
        { key: 'b', top: 1050, height: 100 },
        { key: 'c', top: 1150, height: 100 },
      ]),
    )
    expect(c.settle(layout(1100, [{ key: 'b', top: 0, height: 100 }, { key: 'c', top: 100, height: 100 }]))).toBe(50)
  })

  it('starts from the position read before the change when the browser clamped it after', () => {
    const c = createScrollController({ mode: 'reading' })
    c.prepare(layout(4400, [{ key: 'a', top: 4300, height: 100 }, { key: 'b', top: 4400, height: 100 }]))
    expect(c.settle(layout(300, [{ key: 'b', top: 100, height: 100 }], 700))).toBe(100)
  })
})

describe('following and reading', () => {
  const rows = [{ key: 'a', top: 0, height: 5000 }]

  it('follows the end after a change while following', () => {
    const c = createScrollController()
    c.record(layout(4600, rows))
    expect(c.settle(layout(4600, rows, 5300))).toBe(4900)
  })

  it('a scroll away from the end that the page has not reported yet starts reading', () => {
    const c = createScrollController()
    c.record(layout(4600, rows))
    expect(c.settle(layout(4400, rows, 5300))).toBeNull()
    expect(c.mode()).toBe('reading')
  })

  it('the browser pulling the position up to a shorter end is not the reader', () => {
    const c = createScrollController()
    c.record(layout(4600, rows))
    c.scrolled(layout(4200, rows, 4600))
    expect(c.mode()).toBe('following')
  })

  it('a scroll away from the end between prepare and settle starts reading and is kept', () => {
    const c = createScrollController()
    c.prepare(layout(4600, rows))
    expect(c.settle(layout(4400, rows, 5300))).toBeNull()
    expect(c.mode()).toBe('reading')
  })

  it('a put-back place reads even at the end, until the reader comes back to the end', () => {
    const c = createScrollController()
    c.record(layout(4600, rows))
    c.read()
    expect(c.settle(layout(4600, rows, 5300))).toBeNull()
    c.scrolled(layout(4900, rows, 5300))
    expect(c.mode()).toBe('following')
  })

  it('coming back to the end follows again', () => {
    const c = createScrollController({ mode: 'reading' })
    c.record(layout(3000, rows))
    c.scrolled(layout(4599, rows))
    expect(c.mode()).toBe('following')
  })
})

describe('content that shrinks under the reader', () => {
  it('a position the browser pulled up to a shorter end is not the reader, even with nothing prepared', () => {
    const c = createScrollController({ mode: 'reading' })
    // 500 above the end of a 5000px document, 4100 into a row that begins there.
    c.record(layout(4100, [{ key: 'a', top: 4100, height: 200 }], 5000))
    // The space standing in for the rows off the page was measured too tall, and
    // correcting it halves the content. The row above the reader moves up by 2400,
    // and the browser pulls the position up to the new end, 2200.
    const shrank = layout(2200, [{ key: 'a', top: 1700, height: 200 }], 2600)
    // The reader was 500 above the end and stays there: 1700, not the near-top the
    // clamped position alone would give (2200 - 2400 = -200, i.e. the very top).
    expect(c.settle(shrank)).toBe(1700)
  })

  it('a scroll away from the end is still the base when the content shrinks after it', () => {
    const c = createScrollController({ mode: 'reading' })
    // Reading well above the end, 1000 into a document 5000 tall, on a row at 900.
    c.record(layout(1000, [{ key: 'a', top: 900, height: 200 }], 5000))
    // The content shrinks to 2600 for the same reason, but the position is nowhere
    // near the new end (2200), so it is the reader's own and is kept as the base.
    const shrank = layout(1000, [{ key: 'a', top: 700, height: 200 }], 2600)
    // The row above moved up by 200, so the reader's 1000 goes to 800 — not to the
    // 4200 a base taken from the last settled position would give.
    expect(c.settle(shrank)).toBe(800)
  })
})
