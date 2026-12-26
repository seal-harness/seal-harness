import type { Result } from '../api/client'
import { createResource } from './resource'

function deferred<T>() {
  let resolve!: (v: T) => void
  const promise = new Promise<T>((r) => (resolve = r))
  return { promise, resolve }
}

it('a late reply to an older load never replaces the newer one', async () => {
  const replies = [deferred<Result<string>>(), deferred<Result<string>>()]
  let n = 0
  const r = createResource(() => replies[n++]!.promise)
  r.reload()
  replies[1]!.resolve({ ok: true, value: 'new' })
  await Promise.resolve()
  replies[0]!.resolve({ ok: true, value: 'old' })
  await new Promise((done) => setTimeout(done))
  expect(r.get()).toEqual({ phase: 'ready', data: 'new' })
})

it('a failed load keeps the data it had', async () => {
  const results: Result<string>[] = [{ ok: true, value: 'a' }, { ok: false, error: { kind: 'failed', message: 'x' } }]
  let n = 0
  const r = createResource(async () => results[n++]!)
  await new Promise((done) => setTimeout(done))
  r.reload()
  await new Promise((done) => setTimeout(done))
  expect(r.get()).toMatchObject({ phase: 'failed', data: 'a' })
})
