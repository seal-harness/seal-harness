import { obj, str } from '../decode'
import type { Ports } from '../ports'
import { request } from './client'

function portsWith(http: Ports['http']) {
  const timers: (() => void)[] = []
  const ports = {
    clock: { now: () => 0, setTimer: (_: number, fn: () => void) => (timers.push(fn), () => {}) },
    http,
  } as unknown as Ports
  return { ports, fireTimers: () => timers.forEach((fn) => fn()) }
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
