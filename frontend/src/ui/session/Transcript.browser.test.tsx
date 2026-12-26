import { describe, expect, it } from 'vitest'
import { userEvent } from 'vitest/browser'
import { readingPlace } from '../../core/scroll/position'
import type { TranscriptRow } from '../../core/transcript/messages'
import { startSampler } from '../../test/browser/sampler'
import { driftOf, frame, frames, gapToEnd, keyAt, makeRows, mountTranscript, readAt, toTop, topOf, worstGapToEnd } from '../../test/browser/transcriptFixture'

describe('following a reply', () => {
  it('opens at the end of the session', async () => {
    const m = await mountTranscript(makeRows(40))
    expect(gapToEnd(m)).toBeLessThanOrEqual(1)
  })

  it('keeps the end in view in every frame while a reply grows and messages arrive', async () => {
    const m = await mountTranscript(makeRows(40))
    const worst = await worstGapToEnd(m, async () => {
      for (let i = 0; i < 12; i++) {
        m.grow(30)
        await frame()
      }
      m.append()
      await frame()
      m.grow(40)
    })
    expect(worst).toBeLessThanOrEqual(1)
  })
})

describe('reading', () => {
  it('the first scroll up after opening at the end moves by what the reader scrolled, never towards the top', async () => {
    // The space standing in for the rows off the page is a guess until they are
    // measured. When the guess is too tall the content is drawn too long, and
    // correcting it shrinks the document under the reader: the browser pulls the
    // position up to the new end. That move must not be read as the reader
    // scrolling there and compounded with the anchor's own shift, which lands
    // near the top of the session instead of one screen up.
    const rows = makeRows(600).map((r, i) => ({ ...r, text: `${i}: one line.` }))
    const m = await mountTranscript(rows, 900)
    expect(gapToEnd(m)).toBeLessThanOrEqual(1)
    m.scroller.scrollTop -= 200
    await frames(4)
    // One screen up at most. The document legitimately got shorter, so the
    // position itself moved; being thrown to the top shows up here as a gap of
    // some 38000 px, tens of screens away.
    expect(gapToEnd(m)).toBeLessThanOrEqual(m.scroller.clientHeight)
    // And the reader is still in control: each further scroll moves them up by
    // about what they scrolled, never back towards the end.
    for (let i = 0; i < 3; i++) {
      const before = gapToEnd(m)
      m.scroller.scrollTop -= 100
      await frames(3)
      expect(gapToEnd(m) - before).toBeGreaterThan(50)
      expect(gapToEnd(m)).toBeLessThan(m.scroller.scrollHeight / 4)
    }
  })

  it('a growing reply and arriving messages never move what the reader is looking at', async () => {
    const m = await mountTranscript(makeRows(40))
    m.grow(10)
    await frames(2)
    await readAt(m, 0.5)
    const drift = await driftOf(m, keyAt(m), async () => {
      for (let i = 0; i < 10; i++) {
        m.grow(40)
        await frame()
      }
      m.append()
      await frame()
    })
    expect(drift).toBeLessThanOrEqual(1)
    expect(gapToEnd(m)).toBeGreaterThan(100)
  })

  it('scrolling back to the end follows the reply again', async () => {
    const m = await mountTranscript(makeRows(40))
    await readAt(m, 0.5)
    await readAt(m, 1)
    expect(await worstGapToEnd(m, () => m.grow(80))).toBeLessThanOrEqual(1)
  })
})

describe('jump to latest', () => {
  const button = () => document.querySelector<HTMLButtonElement>('.jump button')
  const pill = () => document.querySelector('.jump .pill')?.textContent ?? null

  it('appears while reading, says how many messages arrived below, and is gone at the end', async () => {
    const m = await mountTranscript(makeRows(40))
    expect(button()).toBeNull()
    await readAt(m, 0.3)
    expect(button()?.textContent).toBe('Jump to latest')
    expect(pill()).toBeNull()
    m.append()
    m.append()
    await frames(2)
    expect(pill()).toBe('2 new messages below')
    await readAt(m, 1)
    expect(button()).toBeNull()
  })

  it('the count of new messages takes the reader to the first of them, then goes', async () => {
    const m = await mountTranscript(makeRows(60))
    await readAt(m, 0.2)
    const long = Array.from({ length: 6 }, () => 'A longer paragraph of new text that takes several lines to show in the reading column.'.repeat(3)).join('\n\n')
    for (let i = 0; i < 4; i++) m.append(long)
    await frames(2)
    expect(pill()).toBe('4 new messages below')
    document.querySelector<HTMLButtonElement>('.jump .pill')!.click()
    await frames(40)
    expect(Math.abs(topOf(m, 'new-1') - 16)).toBeLessThanOrEqual(1)
    expect(pill()).toBeNull()
    expect(button()?.textContent).toBe('Jump to latest')
  })

  it('reaches the real end while a reply keeps growing, then follows it', async () => {
    const m = await mountTranscript(makeRows(40))
    m.grow(10)
    await readAt(m, 0.2)
    button()!.click()
    for (let i = 0; i < 30; i++) {
      m.grow(15)
      await frame()
    }
    expect(gapToEnd(m)).toBeLessThanOrEqual(1)
    expect(await worstGapToEnd(m, () => m.grow(60))).toBeLessThanOrEqual(1)
    expect(button()).toBeNull()
  })

  it('a scroll by the reader during the jump stops it for good', async () => {
    const m = await mountTranscript(makeRows(40))
    await readAt(m, 0.2)
    button()!.click()
    await frames(3)
    m.scroller.dispatchEvent(new WheelEvent('wheel', { deltaY: -100, bubbles: true }))
    m.scroller.scrollTop -= 100
    const stoppedAt = m.scroller.scrollTop
    await frames(30)
    expect(Math.abs(m.scroller.scrollTop - stoppedAt)).toBeLessThanOrEqual(1)
    expect(gapToEnd(m)).toBeGreaterThan(100)
    expect(button()).not.toBeNull()
  })
})

describe('earlier messages', () => {
  const topline = () => document.querySelector('.topline')?.textContent ?? null

  it('scrolling to the top asks for them once there may be more, and only then', async () => {
    const m = await mountTranscript(makeRows(40), 600, 'more')
    await frames(2)
    expect(m.olderAsked()).toBe(0)
    await readAt(m, 0.5)
    expect(m.olderAsked()).toBe(0)
    await toTop(m)
    expect(m.olderAsked()).toBeGreaterThan(0)
  })

  it('arriving above the reader moves nothing they are looking at', async () => {
    const m = await mountTranscript(makeRows(40), 600, 'more')
    await readAt(m, 0.01)
    m.setOlder('loading')
    await frames(2)
    expect(await driftOf(m, keyAt(m, 0.3), () => m.prepend(makeRows(30, 7, 'old')))).toBeLessThanOrEqual(1)
  })

  it('shows loading, a failure that keeps the place with Try again, and the start of the session', async () => {
    const m = await mountTranscript(makeRows(40), 600, 'more')
    await toTop(m)
    m.setOlder('loading')
    await frames(1)
    expect(topline()).toBe('Loading earlier messages…')
    const key = keyAt(m, 0.3)
    const at = m.scroller.scrollTop
    m.setOlder('failed')
    await frames(1)
    expect(topline()).toBe("Couldn't load earlier messages. What you're reading hasn't moved.Try again")
    expect(m.scroller.scrollTop).toBe(at)
    expect(keyAt(m, 0.3)).toBe(key)
    const asked = m.olderAsked()
    document.querySelector<HTMLButtonElement>('.topline button')!.click()
    expect(m.olderAsked()).toBe(asked + 1)
    m.prepend(makeRows(5, 3, 'old'))
    await toTop(m)
    expect(topline()).toBeNull()
    expect(document.querySelector('.sessionstart')).toHaveTextContent('Start of session')
  })

  it('says while missed updates load, and when they failed, with Try again, without moving the reader', async () => {
    const m = await mountTranscript(makeRows(40), 600, 'start')
    await readAt(m, 0.5)
    const key = keyAt(m, 0.3)
    const at = m.scroller.scrollTop
    let retried = 0
    m.source.retryGap = () => void retried++
    const showGap = (gap: 'none' | 'loading' | 'failed') => m.source.set({ phase: 'ready', rows: m.rows(), older: 'start', gap, replaced: new Map() })
    showGap('loading')
    await frames(1)
    expect(topline()).toBe('Some updates were missed. Loading them…')
    showGap('failed')
    await frames(1)
    expect(topline()).toBe('Some updates are missing, so this session may be out of date. Your draft and reading position are kept.Try again')
    document.querySelector<HTMLButtonElement>('.topline button')!.click()
    expect(retried).toBe(1)
    expect(m.scroller.scrollTop).toBe(at)
    expect(keyAt(m, 0.3)).toBe(key)
    showGap('none')
    await frames(1)
    expect(document.querySelector('.topline')).toBeNull()
  })

  it('Go to start takes the reader to the first row, loading earlier messages first', async () => {
    const m = await mountTranscript(makeRows(40), 600, 'more')
    await readAt(m, 0.8)
    const asked = m.olderAsked()
    document.querySelector<HTMLButtonElement>('.tostart button')!.click()
    await frames(2)
    expect(m.olderAsked()).toBe(asked + 1)
    m.prepend(makeRows(5, 3, 'old'))
    await frames(3)
    expect(m.scroller.scrollTop).toBe(0)
    expect(keyAt(m, 0)).toBe(m.rows()[0]!.key)
  })

  it('the line saying "Start of session" never covers the first message', async () => {
    const m = await mountTranscript(makeRows(40), 600, 'start')
    await toTop(m)
    const first = document.querySelector<HTMLElement>(`[data-scroll-key="${m.rows()[0]!.key}"]`)!
    const line = document.querySelector<HTMLElement>('.sessionstart')!
    expect(line).toHaveTextContent('Start of session')
    // The first message starts at or below the top of the view, and the line above it ends at or above that.
    const view = m.scroller.getBoundingClientRect()
    const row = first.getBoundingClientRect()
    expect(row.top).toBeGreaterThanOrEqual(view.top - 1)
    expect(line.getBoundingClientRect().bottom).toBeLessThanOrEqual(row.top + 1)
  })

  it('the line saying "Start of session" scrolls away with the messages, taking no space of its own', async () => {
    const m = await mountTranscript(makeRows(40), 600, 'start')
    await toTop(m)
    // It is in the scrolled content, above the first row, not pinned over the view.
    const line = document.querySelector<HTMLElement>('.sessionstart')!
    expect(m.scroller.contains(line)).toBe(true)
    const rowBefore = topOf(m, m.rows()[0]!.key)
    const lineBefore = line.getBoundingClientRect().top
    m.scroller.scrollTop += 120
    await frames(2)
    // The message moved up by what was scrolled, and the line moved up with it, out of sight.
    expect(rowBefore - topOf(m, m.rows()[0]!.key)).toBeGreaterThan(100)
    const now = document.querySelector<HTMLElement>('.sessionstart')!.getBoundingClientRect()
    expect(now.top).toBeLessThan(lineBefore)
    expect(now.bottom).toBeLessThanOrEqual(0)
  })

  it('the line coming and going as the first rows are drawn never moves the reader', async () => {
    // 60 rows, so the top of the session is not drawn at first and the line is not there.
    const m = await mountTranscript(makeRows(60), 600, 'start')
    expect(document.querySelector('.sessionstart')).toBeNull()
    // Scrolling up, the reader's way, brings the first rows and the line onto the page.
    for (let i = 0; i < 30 && !document.querySelector('.sessionstart'); i++) {
      m.scroller.scrollTop = Math.max(0, m.scroller.scrollTop - 300)
      await frames(2)
    }
    expect(document.querySelector('.sessionstart')).not.toBeNull()
    await toTop(m)
    // At the top the line is above the first message, and scrolling moves it by exactly what was scrolled.
    const first = document.querySelector<HTMLElement>(`[data-scroll-key="${m.rows()[0]!.key}"]`)!
    const lineBox = document.querySelector<HTMLElement>('.sessionstart')!.getBoundingClientRect()
    expect(lineBox.bottom).toBeLessThanOrEqual(first.getBoundingClientRect().top + 1)
    const before = first.getBoundingClientRect().top
    m.scroller.scrollTop += 100
    await frames(2)
    expect(before - first.getBoundingClientRect().top).toBeCloseTo(100, 0)
  })
})

describe('a bounded number of rows on the page', () => {
  const onPage = (m: Awaited<ReturnType<typeof mountTranscript>>) => m.scroller.querySelectorAll('article').length

  async function scrollUp(m: Awaited<ReturnType<typeof mountTranscript>>, steps: number): Promise<number> {
    let most = onPage(m)
    for (let i = 0; i < steps; i++) {
      m.scroller.scrollTop -= m.scroller.clientHeight
      await frames(2)
      most = Math.max(most, onPage(m))
    }
    return most
  }

  it('holds about the same number of rows for a long and a very long session', async () => {
    // The newest rows of both sessions are the same rows.
    const all = makeRows(3000)
    const short = await mountTranscript(all.slice(-300))
    const a = await scrollUp(short, 15)
    const long = await mountTranscript(all)
    const b = await scrollUp(long, 15)
    expect(b).toBeLessThan(150)
    expect(Math.abs(a - b) / a).toBeLessThanOrEqual(0.05)
  })

  it('rows coming back above the reader move nothing they are looking at', async () => {
    const m = await mountTranscript(makeRows(300))
    await readAt(m, 0.5)
    let worst = 0
    for (let i = 0; i < 6; i++) {
      m.scroller.scrollTop -= m.scroller.clientHeight
      await frame()
      const key = keyAt(m, 0.3)
      worst = Math.max(worst, await driftOf(m, key, () => frames(2)))
    }
    expect(worst).toBeLessThanOrEqual(1)
    expect(m.scroller.querySelector('[data-scroll-key="m0"]')).toBeNull()
  })

  it('never drops the row with selected text or keyboard focus', async () => {
    const rows = makeRows(300)
    rows[200] = { ...rows[200]!, text: `${rows[200]!.text} See [the notes](https://example.com/notes).` }
    const m = await mountTranscript(rows)
    while (!m.scroller.querySelector('[data-scroll-key="m200"]')) {
      m.scroller.scrollTop -= m.scroller.clientHeight
      await frames(2)
    }
    const link = m.scroller.querySelector<HTMLAnchorElement>('[data-scroll-key="m200"] a')!
    link.focus()
    const para = m.scroller.querySelector('[data-scroll-key="m201"] p')!
    const sel = document.getSelection()!
    sel.selectAllChildren(para)
    const selected = sel.toString()
    for (let i = 0; i < 40; i++) {
      m.scroller.scrollTop = m.scroller.scrollHeight
      await frames(2)
    }
    expect(gapToEnd(m)).toBeLessThanOrEqual(1)
    expect(document.activeElement).toBe(link)
    expect(m.scroller.querySelector('[data-scroll-key="m201"]')).not.toBeNull()
    expect(document.getSelection()!.toString()).toBe(selected)
    link.blur()
    sel.removeAllRanges()
    m.scroller.scrollTop = m.scroller.scrollHeight - m.scroller.clientHeight - 1
    await frames(4)
    m.scroller.scrollTop = m.scroller.scrollHeight
    await frames(4)
    expect(m.scroller.querySelector('[data-scroll-key="m200"]')).toBeNull()
  })
})

describe('scrolling through a long session', () => {
  const thumb = (m: Awaited<ReturnType<typeof mountTranscript>>) => m.scroller.clientHeight / m.scroller.scrollHeight
  const shown = (m: Awaited<ReturnType<typeof mountTranscript>>) => {
    const r = m.scroller.getBoundingClientRect()
    return Array.from(m.scroller.querySelectorAll('[data-scroll-key]')).some((el) => {
      const b = el.getBoundingClientRect()
      return b.bottom > r.top && b.top < r.bottom
    })
  }

  it('scrolling down from the start never moves the position back', async () => {
    const m = await mountTranscript(makeRows(300))
    await toTop(m)
    const sampler = startSampler(() => m.scroller.scrollTop)
    for (let i = 0; i < 20; i++) {
      await userEvent.wheel(m.scroller, { delta: { y: 200 } })
      await frame()
    }
    await sampler.frames(4)
    const tops = sampler.stop()
    const back = tops.reduce((worst, t, i) => Math.max(worst, (tops[i - 1] ?? t) - t), 0)
    expect(back).toBeLessThanOrEqual(1)
    expect(tops[tops.length - 1]!).toBeGreaterThan(500)
  })

  it('the scrollbar stands for the whole session wherever the reader is', async () => {
    const m = await mountTranscript(makeRows(300))
    await toTop(m)
    const sizes: number[] = []
    for (let i = 0; i < 30; i++) {
      m.scroller.scrollTop += 400
      await frames(2)
      sizes.push(thumb(m))
    }
    expect(Math.max(...sizes) / Math.min(...sizes)).toBeLessThan(1.1)
    // Every row of the session is behind the scrollbar, not only the rows on the page.
    expect(thumb(m)).toBeLessThan(0.05)
  })

  it('a drag of the scrollbar stays where the reader puts it, with rows in view', async () => {
    const m = await mountTranscript(makeRows(300))
    await toTop(m)
    let worst = 0
    for (const f of [0.1, 0.3, 0.5, 0.7, 0.9, 0.6, 0.2]) {
      const to = Math.round((m.scroller.scrollHeight - m.scroller.clientHeight) * f)
      m.scroller.scrollTop = to
      await frames(4)
      worst = Math.max(worst, Math.abs(m.scroller.scrollTop - to) / m.scroller.scrollHeight)
      expect(shown(m)).toBe(true)
    }
    expect(worst).toBeLessThan(0.02)
  })
})

describe('the reading place', () => {
  const memoryPlace = () => {
    const m = new Map<string, string>()
    return readingPlace({ get: (k) => m.get(k) ?? null, set: (k, v) => void m.set(k, v), remove: (k) => void m.delete(k) }, 's1')
  }

  it('a session opened for the first time starts at the end', async () => {
    const m = await mountTranscript(makeRows(300), 600, 'start', memoryPlace())
    expect(gapToEnd(m)).toBeLessThanOrEqual(1)
  })

  it('leaving and coming back returns to exactly the same place', async () => {
    const m = await mountTranscript(makeRows(300), 600, 'start', memoryPlace())
    for (let i = 0; i < 6; i++) {
      m.scroller.scrollTop -= 500
      await frames(2)
    }
    const key = keyAt(m, 0.3)
    const before = topOf(m, key)
    await m.remount()
    expect(Math.abs(topOf(m, key) - before)).toBeLessThanOrEqual(1)
    expect(gapToEnd(m)).toBeGreaterThan(100)
  })

  it('following the end is remembered as such', async () => {
    const m = await mountTranscript(makeRows(300), 600, 'start', memoryPlace())
    await readAt(m, 0.9)
    await readAt(m, 1)
    await m.remount()
    m.grow(80)
    await frames(2)
    expect(gapToEnd(m)).toBeLessThanOrEqual(1)
  })

  it('a place in messages not loaded yet loads earlier messages first', async () => {
    const place = memoryPlace()
    place.save({ at: 'row', key: 'old3', offset: 10 })
    const m = await mountTranscript(makeRows(60), 600, 'more', place)
    expect(m.olderAsked()).toBeGreaterThan(0)
    m.prepend(makeRows(20, 5, 'old'))
    await frames(3)
    expect(Math.abs(topOf(m, 'old3') + 10)).toBeLessThanOrEqual(1)
  })
})

describe('keyboard reading', () => {
  const focusedKey = () => (document.activeElement as HTMLElement | null)?.dataset.scrollKey ?? null
  const tabStops = (m: Awaited<ReturnType<typeof mountTranscript>>) =>
    Array.from(m.scroller.querySelectorAll<HTMLElement>('[data-scroll-key][tabindex="0"]'), (el) => el.dataset.scrollKey)

  it('is a labelled region that describes its keys, with one message as its tab stop', async () => {
    const m = await mountTranscript(makeRows(40))
    expect(m.scroller.getAttribute('aria-label')).toBe('Messages')
    const help = document.getElementById(m.scroller.getAttribute('aria-describedby')!)
    expect(help?.textContent).toContain('Up and Down arrows move between messages')
    expect(tabStops(m)).toEqual(['m39'])
  })

  it('Up and Down move focus between messages, and the tab stop follows', async () => {
    const m = await mountTranscript(makeRows(40))
    m.scroller.querySelector<HTMLElement>('[data-scroll-key="m39"]')!.focus()
    await userEvent.keyboard('{ArrowUp}{ArrowUp}')
    expect(focusedKey()).toBe('m37')
    await userEvent.keyboard('{ArrowDown}')
    expect(focusedKey()).toBe('m38')
    expect(tabStops(m)).toEqual(['m38'])
  })

  it('Home goes to the first message, End back to the last and the end', async () => {
    const m = await mountTranscript(makeRows(300))
    m.scroller.querySelector<HTMLElement>('[data-scroll-key="m299"]')!.focus()
    await userEvent.keyboard('{Home}')
    await frames(2)
    expect(focusedKey()).toBe('m0')
    expect(topOf(m, 'm0')).toBeGreaterThanOrEqual(-1)
    await userEvent.keyboard('{End}')
    await frames(2)
    expect(focusedKey()).toBe('m299')
    expect(gapToEnd(m)).toBeLessThanOrEqual(1)
  })

  it('Page Up scrolls by about a screen; Y goes to your last message; Q to the open question', async () => {
    const m = await mountTranscript(makeRows(40))
    m.scroller.querySelector<HTMLElement>('[data-scroll-key="m39"]')!.focus()
    const at = m.scroller.scrollTop
    await userEvent.keyboard('{PageUp}')
    await frames(2)
    expect(at - m.scroller.scrollTop).toBeGreaterThan(m.scroller.clientHeight * 0.8)
    await userEvent.keyboard('y')
    expect(focusedKey()).toBe('m38')
    const dock = document.createElement('div')
    dock.className = 'dock'
    dock.innerHTML = '<div class="ask"><button type="button">Yes</button></div>'
    document.body.append(dock)
    await userEvent.keyboard('q')
    expect(document.activeElement?.textContent).toBe('Yes')
    dock.remove()
  })
})

describe('new since you last looked', () => {
  const line = () => document.querySelector('[role="separator"][aria-label="New since you last looked"]')

  it('marks the first message newer than what was seen at the end last time', async () => {
    const marks: string[] = []
    await mountTranscript(makeRows(40), 600, 'start', undefined, { before: 'm30', mark: (e) => void marks.push(e) })
    await frames(2)
    expect(line()?.nextElementSibling?.getAttribute('data-scroll-key')).toBe('m31')
    expect(marks[marks.length - 1]).toBe('m39')
  })

  it('shows nothing the first time, nor when nothing is new, and marks nothing while reading', async () => {
    const marks: string[] = []
    const m = await mountTranscript(makeRows(40), 600, 'start', undefined, { before: null, mark: (e) => void marks.push(e) })
    expect(line()).toBeNull()
    await readAt(m, 0.2)
    marks.length = 0
    m.append()
    await frames(3)
    expect(marks).toEqual([])
  })
})

describe('in a slim window, where the whole page scrolls', () => {
  const slim = (rows = makeRows(60), place?: ReturnType<typeof readingPlace>) => mountTranscript(rows, 600, 'start', place, undefined, true)

  it('the page is what scrolls, and it opens at the end', async () => {
    const m = await slim()
    expect(m.scroller.classList.contains('is-slim')).toBe(true)
    expect(gapToEnd(m)).toBeLessThanOrEqual(1)
  })

  it('follows a growing reply', async () => {
    const m = await slim()
    const worst = await worstGapToEnd(m, async () => {
      for (let i = 0; i < 10; i++) {
        m.grow(30)
        await frame()
      }
    })
    expect(worst).toBeLessThanOrEqual(1)
  })

  it('keeps the place while reading, and the jump returns to following', async () => {
    const m = await slim()
    await readAt(m, 0.4)
    expect(await driftOf(m, keyAt(m), async () => {
      for (let i = 0; i < 6; i++) {
        m.grow(40)
        await frame()
      }
      m.append()
    })).toBeLessThanOrEqual(1)
    document.querySelector<HTMLButtonElement>('.jump .btn')!.click()
    await frames(30)
    expect(await worstGapToEnd(m, () => m.grow(50))).toBeLessThanOrEqual(1)
  })

  it('remembers the reading place', async () => {
    const store = new Map<string, string>()
    const place = readingPlace({ get: (k) => store.get(k) ?? null, set: (k, v) => void store.set(k, v), remove: (k) => void store.delete(k) }, 's')
    const m = await slim(makeRows(200), place)
    for (let i = 0; i < 4; i++) {
      m.scroller.scrollTop -= 500
      await frames(2)
    }
    const key = keyAt(m, 0.4)
    const before = topOf(m, key)
    await m.remount()
    expect(Math.abs(topOf(m, key) - before)).toBeLessThanOrEqual(1)
  })
})

describe('wheel over a box that scrolls on its own', () => {
  it('scrolls the transcript instead of trapping the reader in the box', async () => {
    const preamble: TranscriptRow = {
      kind: 'preamble', key: 'pre', entry: 'pre', at: '2026-11-30T14:02:00Z', streaming: false,
      title: 'System prompt', summary: 'A long prompt', body: Array.from({ length: 400 }, (_, i) => `line ${i + 1}`).join('\n'),
      mono: false, what: 'system',
    }
    const m = await mountTranscript([...makeRows(10), preamble, ...makeRows(10)], 600, 'start', undefined, undefined, false, 3)
    const pre = m.scroller.querySelector<HTMLElement>('[data-scroll-key="pre"] pre')!
    expect(pre.scrollHeight).toBeGreaterThan(pre.clientHeight)
    await userEvent.wheel(pre, { delta: { y: 200 } })
    await frames(2)
    expect(m.scroller.scrollTop).toBeGreaterThan(0)
  })
})
