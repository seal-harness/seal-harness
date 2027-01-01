import type { CaptureFacts } from '../bugreport/facts'
import { createFakePorts } from '../connection/fakePorts'
import { MAX_RECORDING_MS, createRecorder, note, type Recorder } from './recorder'
import { fakeRecordingDevice, type FakeRecordingDevice } from './testing'

const tick = () => new Promise((r) => setTimeout(r, 0))

const FACTS: CaptureFacts = {
  page: '/sessions/a',
  at: new Date(2026, 11, 7, 14, 2, 33).getTime(),
  browser: 'TestAgent/1.0',
  window: { width: 800, height: 600, dpr: 1, screenWidth: 800, screenHeight: 600 },
}

function setup(opts: { support?: 'ok' | 'insecure' | 'unsupported' } = {}) {
  const fake = createFakePorts()
  const device = fakeRecordingDevice(opts)
  const saved: { name: string; bytes: Blob }[] = []
  const rec = createRecorder(device, { clock: fake.ports.clock, save: (name, bytes) => saved.push({ name, bytes }) })
  return { fake, device, saved, rec }
}

/** Start and let the picker settle, so the recorder is recording. */
async function begin(rec: Recorder, device: FakeRecordingDevice) {
  const p = rec.start(FACTS)
  await tick()
  await p
  await tick()
  expect(device.starts()).toBe(1)
}

it('records after the picker is answered, then previews and saves', async () => {
  const { fake, device, saved, rec } = setup()
  expect(rec.get().s).toBe('idle')
  device.hold()
  const p = rec.start(FACTS)
  await tick()
  expect(rec.get().s).toBe('pick')
  device.answer()
  await p
  await tick()
  expect(rec.get().s).toBe('recording')

  fake.advance(3000)
  const at = rec.get()
  expect(at.s === 'recording' && at.elapsedMs).toBe(3000)

  await rec.stop()
  expect(rec.get().s).toBe('ready')
  const ready = rec.get()
  expect(ready.s === 'ready' && ready.facts.page).toBe('/sessions/a')
  const name = rec.save()
  expect(name).toMatch(/^seal-recording-\d{4}-\d{2}-\d{2}-\d{6}\.webm$/)
  expect(saved).toHaveLength(1)
  expect(saved[0]!.name).toBe(name)
  // Save keeps the take: the report dialog stays open so its text can be copied.
  expect(rec.get().s).toBe('ready')
  rec.discard()
  expect(rec.get().s).toBe('idle')
  expect(device.stops()).toBe(1)
})

it('says one quiet sentence when the picker is dismissed, and can be pressed again', async () => {
  const { device, rec } = setup()
  device.refuse('dismissed')
  await rec.start(FACTS)
  expect(rec.get()).toEqual({ s: 'failed', why: 'dismissed' })
  expect(note(rec.get(), 'http://x')?.text).toBe('Nothing was recorded.')
  expect(note(rec.get(), 'http://x')?.tone).toBe('plain')
  // Ready again at once, and no timer left behind.
  await rec.start(FACTS)
  expect(rec.get().s).toBe('recording')
})

it('says the same sentence for a plain failure, and is retryable', async () => {
  const { device, rec } = setup()
  device.refuse('failed')
  await rec.start(FACTS)
  expect(rec.get()).toEqual({ s: 'failed', why: 'failed' })
  expect(note(rec.get(), 'http://x')).toEqual({ text: 'Nothing was recorded.', tone: 'plain' })
  await rec.start(FACTS)
  expect(rec.get().s).toBe('recording')
})

it('stops itself at exactly the cap, and not a tick before it', async () => {
  const { fake, device, rec } = setup()
  await begin(rec, device)

  fake.advance(MAX_RECORDING_MS - 1)
  expect(rec.get().s).toBe('recording')

  fake.advance(1)
  await tick()
  expect(rec.get().s).toBe('ready')
  const s = rec.get()
  expect(s.s === 'ready' && s.ms).toBe(MAX_RECORDING_MS)
})

it('keeps the cap when the display tick never fires again', async () => {
  const { fake, device, rec } = setup()
  await begin(rec, device)
  // Drop the tick chain: only the one-shot wake-up remains.
  fake.advance(500)
  const before = rec.get()
  expect(before.s).toBe('recording')
  // The clock reaches the cap in one jump, so any tick that runs sees it.
  fake.advance(MAX_RECORDING_MS)
  await tick()
  expect(rec.get().s).toBe('ready')
})

it('stops once however often stop is called', async () => {
  const { device, rec } = setup()
  await begin(rec, device)
  await Promise.all([rec.stop(), rec.stop(), rec.stop()])
  expect(device.stops()).toBe(1)
  expect(rec.get().s).toBe('ready')
})

it('freezes the figure and refuses more presses while stopping', async () => {
  const { fake, device, rec } = setup()
  await begin(rec, device)
  fake.advance(MAX_RECORDING_MS)
  const stopping = rec.stop()
  const s = rec.get()
  expect(s.s === 'recording' && s.stopping).toBe(true)
  expect(s.s === 'recording' && s.elapsedMs).toBe(MAX_RECORDING_MS)
  fake.advance(5000)
  const after = rec.get()
  // Still frozen: no tick moves a stopping recording.
  expect(after.s === 'recording' && after.elapsedMs).toBe(MAX_RECORDING_MS)
  await stopping
  expect(rec.get().s).toBe('ready')
})

it('previews what it has when the browser ends the share itself', async () => {
  const { device, rec } = setup()
  await begin(rec, device)
  device.end()
  await tick()
  expect(rec.get().s).toBe('ready')
})

it('previews nothing captured as nothing captured, with no Save', async () => {
  const { device, rec } = setup()
  device.yields(null)
  await begin(rec, device)
  await rec.stop()
  const s = rec.get()
  expect(s.s === 'ready' && s.bytes).toBeNull()
  expect(rec.save()).toBeNull()
  // Still the preview, until it is dismissed.
  expect(rec.get().s).toBe('ready')
})

it('keeps the preview open when the writer throws, and forgets it on discard', async () => {
  const fake = createFakePorts()
  const device = fakeRecordingDevice()
  const rec = createRecorder(device, { clock: fake.ports.clock, save: () => { throw new Error('no') } })
  await begin(rec, device)
  await rec.stop()
  expect(rec.save()).toBeNull()
  expect(rec.get().s).toBe('ready')
  rec.discard()
  rec.discard()
  expect(rec.get().s).toBe('idle')
  expect(rec.save()).toBeNull()
})

it('never asks the browser to record where it cannot', async () => {
  for (const why of ['insecure', 'unsupported'] as const) {
    const { device, rec } = setup({ support: why })
    await rec.start(FACTS)
    expect(rec.get()).toEqual({ s: 'unavailable', why })
    expect(device.starts()).toBe(0)
  }
})

it('words each thing it says, and says nothing while it works', () => {
  const address = 'http://192.168.1.20:8080'
  expect(note({ s: 'unavailable', why: 'insecure' }, address)).toEqual({
    text: `Recording needs https:// or localhost. This page is at ${address}.`,
    tone: 'warn',
  })
  expect(note({ s: 'unavailable', why: 'unsupported' }, address)).toEqual({
    text: "This browser can't record video.",
    tone: 'warn',
  })
  expect(note({ s: 'failed', why: 'dismissed' }, address)).toEqual({ text: 'Nothing was recorded.', tone: 'plain' })
  expect(note({ s: 'failed', why: 'failed' }, address)).toEqual({ text: 'Nothing was recorded.', tone: 'plain' })
  for (const s of [{ s: 'idle' }, { s: 'pick' }] as const) expect(note(s, address)).toBeNull()
  expect(note({ s: 'recording', startedAt: 0, elapsedMs: 0, stopping: false }, address)).toBeNull()
  expect(note({ s: 'ready', facts: FACTS, startedAt: 0, ms: 0, type: 'video/webm', bytes: null }, address)).toBeNull()
})

it('reaches no network and writes no stored key, from picking to saving', async () => {
  const { fake, device, rec } = setup()
  await begin(rec, device)
  fake.advance(2000)
  await rec.stop()
  rec.save()
  expect(fake.requests).toEqual([])
  expect(fake.uploads).toEqual([])
  expect(fake.sockets).toEqual([])
  expect(fake.tabEntries()).toEqual([])
  expect(fake.sharedEntries()).toEqual([])
})

it('ignores a second press while the picker is open', async () => {
  const { device, rec } = setup()
  device.hold()
  const first = rec.start(FACTS)
  await tick()
  expect(rec.get().s).toBe('pick')
  await rec.start(FACTS)
  device.answer()
  await first
  await tick()
  expect(device.starts()).toBe(1)
  expect(rec.get().s).toBe('recording')
})

it('ignores start while a preview waits, so the take is not lost', async () => {
  const { device, rec } = setup()
  await begin(rec, device)
  await rec.stop()
  expect(rec.get().s).toBe('ready')
  await rec.start(FACTS)
  expect(rec.get().s).toBe('ready')
  expect(device.starts()).toBe(1)
})
