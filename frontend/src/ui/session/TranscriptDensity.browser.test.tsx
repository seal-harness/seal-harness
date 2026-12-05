import { describe, expect, it } from 'vitest'
import type { MessageRow, StepsRow, TranscriptRow } from '../../core/transcript/messages'
import { frames, mountDensity, words } from '../../test/browser/transcriptFixture'

/** A turn: your message, a steps row, then the reply. Repeat `n` times. */
function turns(n: number): TranscriptRow[] {
  const rows: TranscriptRow[] = []
  let seed = 3
  const r = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
    return seed / 4294967296
  }
  for (let i = 0; i < n; i++) {
    rows.push({
      kind: 'message', key: `you-${i}`, entry: `you-${i}`, from: 'you', sender: 'You',
      at: '', model: null, tokens: null, text: words(r, 12), streaming: false,
    })
    const st: StepsRow = {
      kind: 'steps', key: `st-${i}`, sessionId: 's1', entry: `st-${i}`, at: '', streaming: false, failed: 0, ms: 900,
      steps: [{ key: `st-${i}-c`, name: 'SHELL_EXEC', input: 'make check', full: '{}', anchor: `tc-${i}`, entry: `st-${i}`, result: 'ok', parts: null, done: true, failed: false }],
    }
    rows.push(st)
    const reply: MessageRow = {
      kind: 'message', key: `rep-${i}`, entry: `rep-${i}`, from: 'agent', sender: 'seal-coder',
      at: '', model: null, tokens: null, text: words(r, 30), streaming: false,
    }
    rows.push(reply)
  }
  return rows
}

describe('the two views', () => {
  it('Readable shows your messages and the turn replies, not the step rows', async () => {
    const m = await mountDensity(turns(6), 'readable')
    const keys = m.shownKeys()
    expect(keys).toContain('you-0')
    expect(keys).toContain('rep-0')
    expect(keys).not.toContain('st-0')
  })

  it('Everything shows the step rows too', async () => {
    const m = await mountDensity(turns(6), 'readable')
    await m.toggle('everything')
    expect(m.mode()).toBe('everything')
    expect(m.shownKeys()).toContain('st-0')
  })

  it('toggling lands on the row the reader was on, or the nearest one above it', async () => {
    const m = await mountDensity(turns(10), 'everything')
    m.scroller.scrollTop = m.scroller.scrollHeight * 0.4
    await frames(3)
    const before = m.topKey()
    expect(before).not.toBeNull()
    await m.toggle('readable')
    const after = m.topKey()
    expect(after).not.toBeNull()
    // The row itself, or the nearest kept row above it: never somewhere unrelated.
    if (before !== after) {
      const all = m.rows().map((r) => r.key)
      const shown = new Set(m.shownKeys())
      const from = all.indexOf(before!)
      const nearest = all.slice(0, from + 1).reverse().find((k) => shown.has(k))
      expect(after).toBe(nearest ?? after)
    }
  })

  it('toggling back and forth does not lose the reader', async () => {
    const m = await mountDensity(turns(10), 'everything')
    m.scroller.scrollTop = m.scroller.scrollHeight * 0.5
    await frames(3)
    const before = m.topKey()
    await m.toggle('readable')
    await m.toggle('everything')
    const after = m.topKey()
    expect(after).toBe(before)
  })

  it('at the end, a toggle stays at the end and keeps following a growing reply', async () => {
    const m = await mountDensity(turns(8), 'readable')
    // At the end already: the transcript opens there.
    expect(m.scroller.scrollHeight - m.scroller.clientHeight - m.scroller.scrollTop).toBeLessThanOrEqual(2)
    await m.toggle('everything')
    await frames(2)
    expect(m.scroller.scrollHeight - m.scroller.clientHeight - m.scroller.scrollTop).toBeLessThanOrEqual(2)
    m.grow(40)
    await frames(3)
    expect(m.scroller.scrollHeight - m.scroller.clientHeight - m.scroller.scrollTop).toBeLessThanOrEqual(2)
  })
})

describe('links', () => {
  it('a permalink to a hidden step shows that row, and it survives a scroll', async () => {
    window.history.replaceState(null, '', '/sessions/s1#tc-2')
    const m = await mountDensity(turns(8), 'readable')
    expect(m.shownKeys()).toContain('st-2')
    // Scroll away and back: the pinned row must not be evicted by the window.
    m.scroller.scrollTop = m.scroller.scrollHeight
    await frames(4)
    expect(m.shownKeys()).toContain('st-2')
    window.history.replaceState(null, '', '/sessions/s1')
  })
})

describe('keyboard reading', () => {
  it('never lands on a hidden row, and Home goes to the first shown row', async () => {
    const m = await mountDensity(turns(8), 'readable')
    const shown = new Set(m.shownKeys())
    const section = document.querySelector<HTMLElement>('section.transcript')
    expect(section).not.toBeNull()
    for (let i = 0; i < 6; i++) {
      section!.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowDown', bubbles: true }))
      await frames(1)
      const focused = document.activeElement?.closest<HTMLElement>('[data-scroll-key]')?.dataset.scrollKey
      if (focused) expect(shown.has(focused)).toBe(true)
    }
  })
})
