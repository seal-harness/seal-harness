import type { ConnState } from '../connection/socket'
import { createStore } from '../store'
import type { Frame } from '../wire/stream'
import { followChanges } from './live'

function fakeLive() {
  const fns = new Set<(f: Frame) => void>()
  const state = createStore<ConnState>({ s: 'live' })
  const live = { onFrame: (fn: (f: Frame) => void) => (fns.add(fn), () => { fns.delete(fn) }), state }
  return { live, push: (f: Frame) => fns.forEach((fn) => fn(f)), state }
}

it('refreshes on a change of its own area only', () => {
  const l = fakeLive()
  let n = 0
  followChanges(l.live, 'skills', () => n++)
  l.push({ type: 'changed', what: 'repos' })
  expect(n).toBe(0)
  l.push({ type: 'changed', what: 'skills' })
  expect(n).toBe(1)
})

it('refreshes once after a reconnect, not while staying connected', () => {
  const l = fakeLive()
  let n = 0
  followChanges(l.live, 'repos', () => n++)
  l.state.set({ s: 'live' })
  expect(n).toBe(0)
  l.state.set({ s: 'reconnecting', attempt: 1, nextTryAt: 0 })
  l.state.set({ s: 'connecting' })
  l.state.set({ s: 'live' })
  expect(n).toBe(1)
})

it('stops following when told', () => {
  const l = fakeLive()
  let n = 0
  const stop = followChanges(l.live, 'agent-defs', () => n++)
  stop()
  l.push({ type: 'changed', what: 'agent-defs' })
  l.state.set({ s: 'reconnecting', attempt: 1, nextTryAt: 0 })
  l.state.set({ s: 'live' })
  expect(n).toBe(0)
})
