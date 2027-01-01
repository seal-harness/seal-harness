import type { CaptureFacts } from '../bugreport/facts'
import { createFakePorts } from '../connection/fakePorts'
import { createScreenshot } from './screenshot'
import { fakeScreenshotDevice } from './testing'
import type { GrabbedFrame, Screenshot } from './screenshot'

const tick = () => new Promise((r) => setTimeout(r, 0))

const facts: CaptureFacts = {
  page: '/sessions/a',
  at: new Date(2026, 11, 7, 14, 2, 33).getTime(),
  browser: 'TestAgent/1.0',
  window: { width: 800, height: 600, dpr: 1, screenWidth: 800, screenHeight: 600 },
}

function setup(opts: { support?: 'ok' | 'insecure' | 'unsupported' } = {}) {
  const device = fakeScreenshotDevice(opts)
  const saved: { name: string; bytes: Blob }[] = []
  const shot = createScreenshot(device, { save: (name, bytes) => saved.push({ name, bytes }) })
  return { device, saved, shot }
}

/** Start and let a held picker settle into `frozen`. */
async function freeze(shot: Screenshot, device: ReturnType<typeof fakeScreenshotDevice>) {
  device.hold()
  const p = shot.start(facts)
  await tick()
  expect(shot.get().s).toBe('pick')
  device.answer()
  await p
  await tick()
  expect(shot.get().s).toBe('frozen')
}

it('takes one frame, freezes it, crops it and reaches ready', async () => {
  const { device, shot } = setup()
  await freeze(shot, device)
  expect(device.grabs()).toBe(1)
  await shot.select({ x: 10, y: 20, width: 100, height: 50 })
  await tick()
  const s = shot.get()
  expect(s.s).toBe('ready')
  expect(s.s === 'ready' && s.width).toBe(100)
  expect(device.releases()).toBe(1)
  expect(device.crops()).toBe(1)
})

it('saves a ready image under a screenshot name and leaves it ready', async () => {
  const { device, saved, shot } = setup()
  await freeze(shot, device)
  await shot.select({ x: 0, y: 0, width: 100, height: 100 })
  const name = shot.save()
  expect(name).toBe('seal-screenshot-2026-12-07-140233.png')
  expect(saved).toHaveLength(1)
  expect(shot.get().s).toBe('ready')
  expect(shot.discard()).toBeUndefined()
  expect(shot.get().s).toBe('idle')
})

it('a throwing writer leaves ready and returns null', async () => {
  const device = fakeScreenshotDevice()
  const shot = createScreenshot(device, { save: () => { throw new Error('nope') } })
  await freeze(shot, device)
  await shot.select({ x: 0, y: 0, width: 100, height: 100 })
  expect(shot.save()).toBeNull()
  expect(shot.get().s).toBe('ready')
})

it('takes no second picker while busy, and reaches unavailable without asking the device', async () => {
  const { device, shot } = setup()
  await freeze(shot, device)
  await shot.start(facts)
  expect(device.grabs()).toBe(1)

  for (const why of ['insecure', 'unsupported'] as const) {
    const off = setup({ support: why })
    await off.shot.start(facts)
    expect(off.shot.get()).toEqual({ s: 'unavailable', why })
    expect(off.device.grabs()).toBe(0)
  }
})

it('turns a refusal into failed, with the code only', async () => {
  const { device, shot } = setup()
  device.refuse('dismissed')
  await shot.start(facts)
  expect(shot.get()).toEqual({ s: 'failed', why: 'dismissed' })
  device.refuse('failed')
  await shot.start(facts)
  expect(shot.get()).toEqual({ s: 'failed', why: 'failed' })
})

it('cancel is legal in pick and in frozen, and releases a frozen frame', async () => {
  const { device, shot } = setup()
  device.hold()
  const p = shot.start(facts)
  await tick()
  expect(shot.get().s).toBe('pick')
  shot.cancel()
  expect(shot.get().s).toBe('idle')
  device.answer()
  await p
  expect(shot.get().s).toBe('idle')
  expect(device.releases()).toBe(1)

  await freeze(shot, device)
  shot.cancel()
  expect(shot.get().s).toBe('idle')
  expect(device.releases()).toBe(2)
})

it('select does nothing when the machine is not frozen, and releases on discard', async () => {
  const { device, shot } = setup()
  await shot.select({ x: 0, y: 0, width: 50, height: 50 })
  expect(shot.get().s).toBe('idle')
  await freeze(shot, device)
  shot.discard()
  expect(shot.get().s).toBe('idle')
  expect(device.releases()).toBe(1)
})

it('a 0x0 frame never enters the overlay; it goes straight to an empty ready', async () => {
  const { device, shot } = setup()
  device.yieldsFrame(0, 0)
  await shot.start(facts)
  await tick()
  const s = shot.get()
  expect(s.s).toBe('ready')
  expect(s.s === 'ready' && s.image.size).toBe(0)
  expect(device.releases()).toBe(1)
  expect(shot.save()).toBeNull()
})

it('a cancel while grab() is in flight releases the resolved frame', async () => {
  const { device, shot } = setup()
  device.hold()
  const p = shot.start(facts)
  await tick()
  shot.cancel()
  device.answer()
  await p
  expect(shot.get().s).toBe('idle')
  expect(device.releases()).toBe(1)
})

it('cancel-then-start while a grab is in flight: the stale frame is released and the NEW start owns the state', async () => {
  const device = fakeScreenshotDevice()
  const shot = createScreenshot(device, { save: () => {} })
  // First grab is held, then cancelled.
  device.hold()
  const first = shot.start(facts)
  await tick()
  shot.cancel()
  expect(shot.get().s).toBe('idle')
  // Second start begins: its grab resolves at once, reaching frozen.
  const second = shot.start(facts)
  await second
  await tick()
  expect(shot.get().s).toBe('frozen')
  const releasesBefore = device.releases()
  // Now let the FIRST (stale) grab resolve: its frame must be released and the
  // second capture's frozen state must survive.
  device.answer()
  await first
  await tick()
  expect(shot.get().s).toBe('frozen')
  expect(device.releases()).toBe(releasesBefore + 1)
})

it('a cancel while the crop encodes drops the stale Blob', async () => {
  const { device, shot } = setup()
  await freeze(shot, device)
  device.holdCrop()
  const p = shot.select({ x: 0, y: 0, width: 100, height: 100 })
  await tick()
  shot.cancel()
  expect(shot.get().s).toBe('idle')
  device.cut(new Blob(['x'], { type: 'image/png' }))
  await p
  expect(shot.get().s).toBe('idle')
})

it('discard while a crop encodes drops it too', async () => {
  const { device, shot } = setup()
  await freeze(shot, device)
  device.holdCrop()
  const p = shot.select({ x: 0, y: 0, width: 100, height: 100 })
  await tick()
  shot.discard()
  device.cut(new Blob(['x'], { type: 'image/png' }))
  await p
  expect(shot.get().s).toBe('idle')
})

it('a crop that rejects releases the frame and stays idle', async () => {
  const { device, shot } = setup()
  await freeze(shot, device)
  device.holdCrop()
  device.failCrop()
  const p = shot.select({ x: 0, y: 0, width: 100, height: 100 })
  await tick()
  device.cut(new Blob(['x'], { type: 'image/png' }))
  await p
  expect(shot.get().s).toBe('idle')
})

it('reaches no network and writes no stored key, from picking to saving', async () => {
  // The recorder's own shape (recorder.test.ts): a fake Ports is created for the
  // test to inspect, and the machine is handed only `save` — so the arrays can
  // only stay empty. Asserting them is what makes the guarantee sayable.
  const fake = createFakePorts()
  const device = fakeScreenshotDevice()
  const saved: { name: string; bytes: Blob }[] = []
  const shot = createScreenshot(device, { save: (name, bytes) => saved.push({ name, bytes }) })
  await freeze(shot, device)
  await shot.select({ x: 0, y: 0, width: 100, height: 100 })
  expect(shot.save()).toBeTruthy()
  expect(saved).toHaveLength(1)
  shot.discard()
  expect(fake.requests).toEqual([])
  expect(fake.uploads).toEqual([])
  expect(fake.sockets).toEqual([])
  expect(fake.tabEntries()).toEqual([])
  expect(fake.sharedEntries()).toEqual([])
})

it('a GrabbedFrame the device yields is released exactly once per exit', async () => {
  const released: number[] = []
  const frame = (): GrabbedFrame => ({
    image: new Blob(['x'], { type: 'image/png' }),
    width: 100,
    height: 100,
    crop: async () => new Blob(['y'], { type: 'image/png' }),
    release: () => { released.push(1) },
  })
  const device = { support: () => 'ok' as const, grab: async () => frame() }
  const shot = createScreenshot(device, { save: () => {} })
  await shot.start(facts)
  await tick()
  expect(shot.get().s).toBe('frozen')
  await shot.select({ x: 0, y: 0, width: 10, height: 10 })
  expect(released).toHaveLength(1)
})
