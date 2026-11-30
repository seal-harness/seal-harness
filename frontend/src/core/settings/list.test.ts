import type { Result } from '../api/client'
import { createItemList } from './list'

type Item = { id: string; v: number }

function deferred<T>() {
  let resolve!: (v: T) => void
  const promise = new Promise<T>((r) => (resolve = r))
  return { promise, resolve }
}

const tick = () => new Promise((done) => setTimeout(done))

it('an item put after a load started is not undone by that load', async () => {
  const reply = deferred<Result<Item[]>>()
  const list = createItemList(() => reply.promise, (i: Item) => i.id)
  list.put({ id: 'a', v: 2 })
  reply.resolve({ ok: true, value: [{ id: 'a', v: 1 }] })
  await tick()
  expect(list.get()).toEqual({ phase: 'ready', data: [{ id: 'a', v: 2 }] })
})

it('put replaces an item in place or adds it; remove drops it', async () => {
  const list = createItemList(async () => ({ ok: true, value: [{ id: 'a', v: 1 }, { id: 'b', v: 1 }] }), (i: Item) => i.id)
  await tick()
  list.put({ id: 'a', v: 5 })
  list.put({ id: 'c', v: 1 })
  list.remove('b')
  expect(list.get()).toEqual({ phase: 'ready', data: [{ id: 'a', v: 5 }, { id: 'c', v: 1 }] })
})

it('a failed load keeps the items it had', async () => {
  const replies: Result<Item[]>[] = [{ ok: true, value: [{ id: 'a', v: 1 }] }, { ok: false, error: { kind: 'failed', message: 'x' } }]
  let n = 0
  const list = createItemList(async () => replies[n++]!, (i: Item) => i.id)
  await tick()
  list.reload()
  await tick()
  expect(list.get()).toMatchObject({ phase: 'failed', data: [{ id: 'a', v: 1 }] })
})
