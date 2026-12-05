import { createFakePorts } from '../connection/fakePorts'
import type { Ports } from '../ports'
import { SUGGEST_DEBUG_KEY } from './suggestDebug'
import { createSuggestions, SUGGEST_DEBOUNCE_MS } from './suggestions'

const input = (message: string) => ({ message, open: ['repo', 'model'] as const, known: {} })

/** Let every promise the request chain queued run. The chain is transport ->
 *  deadline -> decode, so one tick is not enough. */
const settle = async () => { for (let i = 0; i < 12; i += 1) await Promise.resolve() }

/** An answer body, so the fake gateway's reply is a real shape. */
const answer = { suggestions: { repo: { value: 'acme/widgets', probability: 0.9 } }, skipped: {} }

describe('the suggestion store', () => {
  it('asks once for five keystrokes inside the settle window, not five times', async () => {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: answer }))
    const s = createSuggestions(f.ports, () => true)
    for (const n of [1, 2, 3, 4, 5]) {
      s.ask(input(`a message of several words ${n}`))
      f.advance(100)
    }
    // Nothing has gone out yet: the window has not elapsed.
    expect(f.requests).toHaveLength(0)
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(f.requests).toHaveLength(1)
    // And it asked with the newest message, not the first.
    expect(f.requests[0]?.body).toMatchObject({ message: 'a message of several words 5' })
  })

  it('ignores an answer for an older ask, so a slow model cannot land a stale guess', async () => {
    const f = createFakePorts()
    const pending: Array<(v: { status: number; body: unknown }) => void> = []
    let call = 0
    f.answerHttp(() => {
      call += 1
      if (call === 1) return new Promise<{ status: number; body: unknown }>((resolve) => { pending.push(resolve) })
      return { status: 200, body: { suggestions: { repo: { value: 'newer', probability: 0.9 } }, skipped: {} } }
    })
    const s = createSuggestions(f.ports, () => true)
    s.ask(input('an older message that will settle first'))
    f.advance(SUGGEST_DEBOUNCE_MS)
    // The first ask is in flight; a newer one supersedes it.
    s.ask(input('a newer message that must win'))
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(s.get().suggestions.repo?.value).toBe('newer')
    // The stale answer arrives late and changes nothing.
    pending[0]?.({ status: 200, body: { suggestions: { repo: { value: 'older', probability: 0.9 } }, skipped: {} } })
    await settle()
    expect(s.get().suggestions.repo?.value).toBe('newer')
  })

  it('cancels the in-flight request when a newer ask starts, rather than only ignoring it', async () => {
    const f = createFakePorts()
    f.answerHttp(() => new Promise(() => {}))
    const s = createSuggestions(f.ports, () => true)
    s.ask(input('the first message that will be superseded'))
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(f.requests).toHaveLength(1)
    s.ask(input('the second message that supersedes it'))
    // The first request's signal is aborted, so the transport really stops.
    expect(f.requests[0]?.signal?.aborted).toBe(true)
  })

  it('reset() discards the standing answer and cancels a pending ask', async () => {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: answer }))
    const s = createSuggestions(f.ports, () => true)
    s.ask(input('a message that produces an answer'))
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(s.get().suggestions.repo?.value).toBe('acme/widgets')
    s.reset()
    expect(s.get()).toEqual({ suggestions: {}, skipped: {} })
    expect(s.cleared()).toEqual({})
  })

  it('reset() cancels a pending ask so pressing Start sends nothing', async () => {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: answer }))
    const s = createSuggestions(f.ports, () => true)
    s.ask(input('a message typed just before Start'))
    s.reset()
    f.advance(SUGGEST_DEBOUNCE_MS * 2)
    await settle()
    expect(f.requests).toHaveLength(0)
  })

  it('treats an empty answer as an ordinary answer, not an error', async () => {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: {} }))
    const s = createSuggestions(f.ports, () => true)
    s.ask(input('a message that suggests nothing'))
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(s.get()).toEqual({ suggestions: {}, skipped: {} })
  })

  it('treats a gateway failure as "nothing to suggest", never as an error the page shows', async () => {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 500, body: { error: 'boom' } }))
    const s = createSuggestions(f.ports, () => true)
    s.ask(input('a message while the gateway is down'))
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(s.get()).toEqual({ suggestions: {}, skipped: {} })
  })

  it('reads the feature flag at ask time, so a page that builds the store before the server greets still asks', async () => {
    // This is the bug that made the feature silently do nothing in a real page:
    // the gateway's feature list arrives over the socket a moment after the first
    // render, so a flag captured when the store was built was always false. The
    // store is constructed while the answer is still "off", then the server greets.
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: answer }))
    let on = false
    const s = createSuggestions(f.ports, () => on)
    on = true
    s.ask(input('a message typed after the server greeted'))
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(f.requests).toHaveLength(1)
    expect(s.get().suggestions.repo?.value).toBe('acme/widgets')
  })

  it('makes zero requests when the feature is off', async () => {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: answer }))
    const s = createSuggestions(f.ports, () => false)
    s.ask(input('the feature is off, so this message must not leave'))
    f.advance(SUGGEST_DEBOUNCE_MS * 4)
    await settle()
    expect(f.requests).toHaveLength(0)
  })

  it('owns `cleared` in memory and never writes it to a store that outlives the page', () => {
    const f = createFakePorts()
    const writes: string[] = []
    const watch = (p: Ports): Ports => ({
      ...p,
      tabStore: { ...p.tabStore, set: (k, v) => { writes.push(k); p.tabStore.set(k, v) } },
    })
    const s = createSuggestions(watch(f.ports), () => true)
    s.clear('repo')
    s.clearAll(['agent', 'model'])
    expect(s.cleared()).toEqual({ repo: true, agent: true, model: true })
    // Nothing at all was persisted: this is state about the person, and the
    // frozen requirements say nothing new is collected.
    expect(writes).toEqual([])
  })
})

describe('the suggestion trace', () => {
  it('says nothing while the switch is off', async () => {
    const spy = vi.spyOn(console, 'debug').mockImplementation(() => {})
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: answer }))
    const s = createSuggestions(f.ports, () => true)
    s.ask(input('a message that will be asked about'))
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(spy).not.toHaveBeenCalled()
    spy.mockRestore()
  })

  it('names each step, including the server\'s own reason, when asked for it', async () => {
    const spy = vi.spyOn(console, 'debug').mockImplementation(() => {})
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: { suggestions: {}, skipped: {}, why: 'not-configured' } }))
    // The switch is read when the store is built, exactly as a page does after a
    // reload, so it must be set before construction.
    f.ports.tabStore.set(SUGGEST_DEBUG_KEY, '1')
    const s = createSuggestions(f.ports, () => true)
    s.ask(input('a message that will be asked about'))
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    const lines = spy.mock.calls.map((c) => String(c[0]))
    expect(lines.some((l) => l.includes('ask scheduled'))).toBe(true)
    expect(lines.some((l) => l.includes('POST /api/sessions/suggest'))).toBe(true)
    expect(lines.some((l) => l.includes('why=not-configured'))).toBe(true)
    // The message itself is never in the trace.
    expect(lines.join('\n')).not.toContain('a message that will be asked about')
    spy.mockRestore()
  })
})
