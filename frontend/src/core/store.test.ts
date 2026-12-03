import { createFrameStore, createStore } from './store'

it('a store tells subscribers about each change, not about the same value', () => {
  const s = createStore(1)
  const seen: number[] = []
  s.subscribe(() => seen.push(s.get()))
  s.set(2)
  s.set(2)
  s.update((n) => n + 1)
  expect(seen).toEqual([2, 3])
})

it('a frame store publishes many changes once per frame, with the latest value', () => {
  const queued: (() => void)[] = []
  const s = createFrameStore(0, { request: (fn) => (queued.push(fn), () => {}) })
  let calls = 0
  s.subscribe(() => calls++)
  for (let i = 1; i <= 50; i++) s.set(i)
  expect(s.working()).toBe(50)
  expect(s.get()).toBe(0)
  expect(queued).toHaveLength(1)
  queued.shift()!()
  expect(calls).toBe(1)
  expect(s.get()).toBe(50)
})
