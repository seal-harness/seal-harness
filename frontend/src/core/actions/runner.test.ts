import type { Result } from '../api/client'
import { createAction } from './runner'

it('two starts while pending make one request', async () => {
  let calls = 0
  let finish!: (r: Result<unknown>) => void
  const a = createAction(() => { calls++; return new Promise<Result<unknown>>((r) => (finish = r)) })
  const first = a.start(undefined)
  void a.start(undefined)
  expect(calls).toBe(1)
  finish({ ok: true, value: null })
  expect(await first).toEqual({ phase: 'done' })
})

it('no answer ends as unknown, a refusal as refused', async () => {
  const lost = createAction(async () => ({ ok: false, error: { kind: 'unknown', message: 'x' } }) as Result<unknown>)
  expect((await lost.start(undefined)).phase).toBe('unknown')
  const no = createAction(async () => ({ ok: false, error: { kind: 'refused', status: 409, message: 'busy' } }) as Result<unknown>)
  expect(await no.start(undefined)).toMatchObject({ phase: 'refused', error: { message: 'busy' } })
})
