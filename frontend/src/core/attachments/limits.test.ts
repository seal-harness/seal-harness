import type { AttachmentSettings } from '../api/attachments'
import type { Result } from '../api/client'
import type { ConnState } from '../connection/socket'
import { createStore } from '../store'
import type { Frame } from '../wire/stream'
import { createAttachmentLimits } from './limits'

const tick = () => new Promise((r) => setTimeout(r))

const settings = (maxFileMb: number): AttachmentSettings => ({
  limits: { maxFileMb, maxFilesPerMessage: 10, maxUnsentMbPerSession: 200 },
  defaults: { maxFileMb: 20, maxFilesPerMessage: 10, maxUnsentMbPerSession: 200 },
  bounds: { maxFileMb: { min: 1, max: 100 }, maxFilesPerMessage: { min: 1, max: 50 }, maxUnsentMbPerSession: { min: 1, max: 1000 } },
})

function source(answers: Result<AttachmentSettings>[]) {
  let loads = 0
  const load = async () => answers[Math.min(loads++, answers.length - 1)]!
  return { load, loads: () => loads }
}

it('loads nothing until first needed, then once however often needed', async () => {
  const s = source([{ ok: true, value: settings(5) }])
  const l = createAttachmentLimits(s.load)
  expect(s.loads()).toBe(0)
  expect(l.limits()).toBeNull()
  l.need()
  l.need()
  await tick()
  l.need()
  expect(s.loads()).toBe(1)
  expect(l.limits()).toEqual(settings(5).limits)
})

it('a failed load is tried again the next time the limits are needed', async () => {
  const s = source([{ ok: false, error: { kind: 'failed', message: 'x' } }, { ok: true, value: settings(7) }])
  const l = createAttachmentLimits(s.load)
  l.need()
  await tick()
  expect(l.limits()).toBeNull()
  l.need()
  await tick()
  expect(l.limits()?.maxFileMb).toBe(7)
})

it('a refresh during a load causes one more load; a saved answer is shown at once', async () => {
  const s = source([{ ok: true, value: settings(5) }, { ok: true, value: settings(6) }])
  const l = createAttachmentLimits(s.load)
  l.need()
  l.refresh()
  l.refresh()
  await tick()
  await tick()
  expect(s.loads()).toBe(2)
  expect(l.limits()?.maxFileMb).toBe(6)
  l.put(settings(9))
  expect(l.get()?.limits.maxFileMb).toBe(9)
})

it('loads again after a reconnect once they were needed', async () => {
  const s = source([{ ok: true, value: settings(5) }])
  const l = createAttachmentLimits(s.load)
  const state = createStore<ConnState>({ s: 'live' })
  const live = { onFrame: (_fn: (f: Frame) => void) => () => {}, state }
  const stop = l.follow(live)
  state.set({ s: 'reconnecting', attempt: 1, nextTryAt: 0 })
  state.set({ s: 'live' })
  await tick()
  expect(s.loads()).toBe(0)
  l.need()
  await tick()
  state.set({ s: 'reconnecting', attempt: 1, nextTryAt: 0 })
  state.set({ s: 'live' })
  await tick()
  expect(s.loads()).toBe(2)
  stop()
})

it('loads again when the gateway says the limits changed, once they were needed', async () => {
  const s = source([{ ok: true, value: settings(5) }, { ok: true, value: settings(7) }])
  const l = createAttachmentLimits(s.load)
  const frames: ((f: Frame) => void)[] = []
  const live = { onFrame: (fn: (f: Frame) => void) => { frames.push(fn); return () => {} }, state: createStore<ConnState>({ s: 'live' }) }
  const stop = l.follow(live)
  const send = (f: Frame) => frames.forEach((fn) => fn(f))
  send({ type: 'changed', what: 'attachments' })
  await tick()
  expect(s.loads()).toBe(0)
  l.need()
  await tick()
  send({ type: 'changed', what: 'skills' })
  await tick()
  expect(s.loads()).toBe(1)
  send({ type: 'changed', what: 'attachments' })
  await tick()
  expect(s.loads()).toBe(2)
  expect(l.limits()?.maxFileMb).toBe(7)
  stop()
})

it('ready resolves once the limits are known, or once their load failed', async () => {
  const s = source([{ ok: false, error: { kind: 'failed', message: 'x' } }, { ok: true, value: settings(3) }])
  const l = createAttachmentLimits(s.load)
  await l.ready()
  expect(l.limits()).toBeNull()
  await l.ready()
  expect(l.limits()?.maxFileMb).toBe(3)
  await l.ready()
  expect(s.loads()).toBe(2)
})
