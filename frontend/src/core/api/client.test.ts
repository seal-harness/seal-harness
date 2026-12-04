import { obj, str } from '../decode'
import type { HttpRequest, Ports } from '../ports'
import { perf } from '../perf/perf'
import { isSettingsUnreadable, isVaultLocked, request, requestFile } from './client'

function portsWith(http: Ports['http']) {
  const timers: (() => void)[] = []
  // Every request handed to the transport, so a test can look at the signal it carried.
  const seen: HttpRequest[] = []
  const ports = {
    clock: { now: () => 0, setTimer: (_: number, fn: () => void) => (timers.push(fn), () => {}) },
    http: (req: HttpRequest) => (seen.push(req), http(req)),
  } as unknown as Ports
  return { ports, seen, fireTimers: () => timers.forEach((fn) => fn()) }
}

const named = obj({ name: str })

it('a missed deadline, a damaged body and a sign-in request are three different results', async () => {
  const hanging = portsWith((req) => new Promise((_, reject) => req.signal!.addEventListener('abort', () => reject(new Error('aborted')))))
  const late = request(hanging.ports, { method: 'GET', path: '/x' }, named)
  hanging.fireTimers()
  expect((await late)).toMatchObject({ ok: false, error: { kind: 'unknown' } })

  const damaged = portsWith(async () => ({ status: 200, body: { name: 42 } }))
  expect(await request(damaged.ports, { method: 'GET', path: '/x' }, named)).toMatchObject({ ok: false, error: { kind: 'failed' } })

  const signedOut = portsWith(async () => ({ status: 401, body: null }))
  expect(await request(signedOut.ports, { method: 'GET', path: '/x' }, named)).toMatchObject({ ok: false, error: { kind: 'signed-out' } })
})

it("passes the gateway's reason for a refusal and decodes a good answer", async () => {
  const refused = portsWith(async () => ({ status: 404, body: { error: 'session not found' } }))
  expect(await request(refused.ports, { method: 'GET', path: '/x' }, named)).toEqual({
    ok: false, error: { kind: 'refused', status: 404, message: 'session not found' },
  })
  const good = portsWith(async () => ({ status: 200, body: { name: 'a', extra: 1 } }))
  expect(await request(good.ports, { method: 'GET', path: '/x' }, named)).toEqual({ ok: true, value: { name: 'a' } })
})

it("keeps the gateway's error code and hint so a screen can tell refusals apart", async () => {
  const refused = portsWith(async () => ({ status: 403, body: { error: 'link refused', code: 'grant_invalid', hint: 'make a new link' } }))
  expect(await request(refused.ports, { method: 'POST', path: '/x' }, named)).toEqual({
    ok: false, error: { kind: 'refused', status: 403, message: 'link refused', code: 'grant_invalid', hint: 'make a new link' },
  })
})

describe('requestFile', () => {
  const filePorts = (httpFile: Ports['httpFile']) => ({ ...portsWith(async () => ({ status: 200, body: null })).ports, httpFile }) as Ports

  it('gives the bytes and headers of a good answer', async () => {
    const bytes = new Blob(['hello'])
    const ports = filePorts(async () => ({ status: 200, headers: { 'x-truncated': 'true' }, bytes }))
    expect(await requestFile(ports, { method: 'GET', path: '/f' })).toEqual({ ok: true, value: { bytes, headers: { 'x-truncated': 'true' } } })
  })

  it("reads a refusal's reason from its body, and tells sign-in, refusal and failure apart", async () => {
    const answer = (status: number, text: string) => filePorts(async () => ({ status, headers: {}, bytes: new Blob([text]) }))
    expect(await requestFile(answer(403, '{"error":"outside the workspace"}'), { method: 'GET', path: '/f' })).toEqual({
      ok: false, error: { kind: 'refused', status: 403, message: 'outside the workspace' },
    })
    expect(await requestFile(answer(404, 'not json'), { method: 'GET', path: '/f' })).toMatchObject({ ok: false, error: { kind: 'refused', message: 'Seal refused the request.' } })
    expect(await requestFile(answer(401, ''), { method: 'GET', path: '/f' })).toMatchObject({ ok: false, error: { kind: 'signed-out' } })
    expect(await requestFile(answer(500, ''), { method: 'GET', path: '/f' })).toMatchObject({ ok: false, error: { kind: 'failed' } })
  })

  it('a request that throws or misses its deadline reads as no answer', async () => {
    const down = filePorts(async () => { throw new TypeError('network') })
    expect(await requestFile(down, { method: 'GET', path: '/f' })).toMatchObject({ ok: false, error: { kind: 'unknown', message: 'Seal could not be reached.' } })
    const hanging = portsWith(async () => ({ status: 200, body: null }))
    const ports = { ...hanging.ports, httpFile: (req) => new Promise((_, reject) => req.signal!.addEventListener('abort', () => reject(new Error('aborted')))) } as Ports
    const late = requestFile(ports, { method: 'GET', path: '/f' })
    hanging.fireTimers()
    expect(await late).toMatchObject({ ok: false, error: { kind: 'unknown', message: 'No answer in time.' } })
  })
})

it("tells a locked vault apart from other failures by the gateway's code, not its words", () => {
  expect(isVaultLocked({ kind: 'failed', message: 'vault locked — run /vault unlock', code: 'vault_locked' })).toBe(true)
  expect(isVaultLocked({ kind: 'failed', message: 'Something else', code: 'vault_locked' })).toBe(true)
  expect(isVaultLocked({ kind: 'failed', message: 'VaultLocked' })).toBe(false)
  expect(isVaultLocked({ kind: 'failed', message: 'the vault is not open', code: 'internal' })).toBe(false)
})

it('tells an unreadable settings file by its code', () => {
  expect(isSettingsUnreadable({ kind: 'failed', status: 503, message: 'x', code: 'settings_unreadable' })).toBe(true)
  expect(isSettingsUnreadable({ kind: 'failed', status: 503, message: "Seal can't read its settings file" })).toBe(false)
})

it('while the performance panel is on, a request is timed under its route, with the server phases it sent', async () => {
  const p = portsWith(async () => ({ status: 200, body: [{ name: 'a' }], timing: 'tt;dur=4;desc="total", n;desc="1"' }))
  perf.setEnabled(true)
  try {
    await request(p.ports, { method: 'GET', path: '/api/sessions/s-1/transcript?limit=50' }, (v) => v)
    const ops = perf.get().operations
    expect(ops.get('server.GET /api/sessions/:id/transcript')?.[0]).toMatchObject({ count: 1, meta: { status: 200 } })
    expect(ops.get('server.GET /api/sessions/:id/transcript.total')).toEqual([{ durMs: 4, count: 1 }])
  } finally {
    perf.setEnabled(false)
  }
  await request(p.ports, { method: 'GET', path: '/api/lists' }, (v) => v)
  expect(perf.get().operations.size).toBe(0)
})

describe('a caller-supplied signal', () => {
  it('aborting it aborts the request that is in flight, so a superseded ask is cancelled, not merely ignored', async () => {
    const hang = portsWith((req) => new Promise((_, reject) => req.signal!.addEventListener('abort', () => reject(new Error('aborted')))))
    const caller = new AbortController()
    const pending = request(hang.ports, { method: 'POST', path: '/api/sessions/suggest', body: {} }, named, 15_000, caller.signal)
    caller.abort()
    expect(await pending).toMatchObject({ ok: false, error: { kind: 'unknown' } })
    // The signal the gateway's request carried is the one that was aborted, so the
    // transport really stopped — not just the answer being thrown away on arrival.
    expect(hang.seen[0]?.signal?.aborted).toBe(true)
  })

  it('the deadline still fires on its own when the caller has no signal to give', async () => {
    const hang = portsWith((req) => new Promise((_, reject) => req.signal!.addEventListener('abort', () => reject(new Error('aborted')))))
    const late = request(hang.ports, { method: 'GET', path: '/x' }, named, 15_000, undefined)
    hang.fireTimers()
    expect(await late).toMatchObject({ ok: false, error: { kind: 'unknown', message: 'No answer in time.' } })
    expect(hang.seen[0]?.signal?.aborted).toBe(true)
  })

  it('a signal that is already aborted gives no answer rather than a request nobody wanted', async () => {
    const p = portsWith(async () => ({ status: 200, body: { name: 'a' } }))
    const caller = new AbortController()
    caller.abort()
    expect(await request(p.ports, { method: 'GET', path: '/x' }, named, 15_000, caller.signal))
      .toMatchObject({ ok: false, error: { kind: 'unknown' } })
    // An already-aborted signal sends nothing at all, as the browser's own request would.
    expect(p.seen).toEqual([])
  })
})
