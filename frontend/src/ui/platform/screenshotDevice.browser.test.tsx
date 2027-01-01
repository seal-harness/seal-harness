import { afterEach, expect, it, vi } from 'vitest'
import { browserScreenshot } from './screenshotDevice'

/**
 * The still-frame device, in a real browser. `getDisplayMedia` is stubbed — a
 * test cannot drive the browser's own picker — but the canvas, the track and the
 * PNG are the real ones. What matters here is that every exit stops the tracks:
 * the sharing indicator must never outlive the grab.
 */

const realGetDisplayMedia = navigator.mediaDevices?.getDisplayMedia

afterEach(() => {
  vi.restoreAllMocks()
  Object.defineProperty(navigator.mediaDevices, 'getDisplayMedia', {
    configurable: true,
    writable: true,
    value: realGetDisplayMedia,
  })
})

/** A canvas that is really painted, so `captureStream` has frames. */
function paintedStream(): MediaStream {
  const canvas = document.createElement('canvas')
  canvas.width = 64
  canvas.height = 48
  canvas.style.cssText = 'position:fixed;left:0;top:0;opacity:0.01;pointer-events:none'
  document.body.appendChild(canvas)
  const ctx = canvas.getContext('2d')!
  ctx.fillStyle = '#3366cc'
  ctx.fillRect(0, 0, 64, 48)
  return canvas.captureStream(10)
}

function stub(stream: () => MediaStream) {
  navigator.mediaDevices.getDisplayMedia = (async () => stream()) as typeof navigator.mediaDevices.getDisplayMedia
}

const liveTracks = (s: MediaStream) => s.getTracks().filter((t) => t.readyState === 'live').length

it('takes one PNG frame of the frame size and stops every track', async () => {
  const stream = paintedStream()
  stub(() => stream)
  const frame = await browserScreenshot.grab()
  expect(frame.width).toBe(64)
  expect(frame.height).toBe(48)
  expect(frame.image.size).toBeGreaterThan(0)
  expect(liveTracks(stream)).toBe(0)
})

it('crops exactly the rectangle asked for: the PNG decodes to its size', async () => {
  const stream = paintedStream()
  stub(() => stream)
  const frame = await browserScreenshot.grab()
  const png = await frame.crop({ x: 4, y: 4, width: 20, height: 10 })
  expect(png.type).toBe('image/png')
  const bmp = await createImageBitmap(png)
  expect({ w: bmp.width, h: bmp.height }).toEqual({ w: 20, h: 10 })
  bmp.close()
})

it('stops every track when grabFrame never answers (the deadline)', async () => {
  // A browser whose grabFrame never settles: the FRAME_DEADLINE_MS path must end
  // the grab, with an empty frame and no live track.
  const stream = paintedStream()
  stub(() => stream)
  const real = globalThis.ImageCapture
  globalThis.ImageCapture = class {
    grabFrame(): Promise<ImageBitmap> { return new Promise<ImageBitmap>(() => {}) }
  } as unknown as typeof ImageCapture
  try {
    const frame = await browserScreenshot.grab()
    expect(frame.width).toBe(0)
    expect(frame.image.size).toBe(0)
    expect(liveTracks(stream)).toBe(0)
  } finally {
    globalThis.ImageCapture = real
  }
}, 10_000)

it('settles with an empty frame when the share ends before a frame arrives', async () => {
  const stream = paintedStream()
  stub(() => stream)
  // The person presses the browser's own "Stop sharing": the track ends. The
  // test stops it itself, so it asserts only what the device promised — it
  // settles with no frame (it must not hang), not that the track is stopped.
  for (const t of stream.getTracks()) t.stop()
  const frame = await browserScreenshot.grab()
  expect(frame.width).toBe(0)
  expect(frame.image.size).toBe(0)
})

it('an ImageCapture that rejects still stops every track and yields no frame', async () => {
  const stream = paintedStream()
  stub(() => stream)
  const real = globalThis.ImageCapture
  globalThis.ImageCapture = class {
    grabFrame(): Promise<ImageBitmap> { return Promise.reject(new Error('no frame')) }
  } as unknown as typeof ImageCapture
  try {
    const frame = await browserScreenshot.grab()
    expect(frame.width).toBe(0)
    expect(frame.image.size).toBe(0)
    expect(liveTracks(stream)).toBe(0)
  } finally {
    globalThis.ImageCapture = real
  }
})

it('a stream with no video track yields an empty frame and still stops its tracks', async () => {
  // An audio-only stream: nothing stopped by the test, so the assertion is the
  // device's own `finally` doing the work.
  const ac = new AudioContext()
  const stream = ac.createMediaStreamDestination().stream
  expect(stream.getVideoTracks()).toHaveLength(0)
  stub(() => stream)
  const frame = await browserScreenshot.grab()
  expect(frame.width).toBe(0)
  expect(frame.image.size).toBe(0)
  expect(liveTracks(stream)).toBe(0)
})

it('a dismissed picker is dismissed; anything else is a failure', async () => {
  for (const name of ['NotAllowedError', 'AbortError']) {
    navigator.mediaDevices.getDisplayMedia = (async () => { throw Object.assign(new Error('no'), { name }) }) as typeof navigator.mediaDevices.getDisplayMedia
    await expect(browserScreenshot.grab()).rejects.toBe('dismissed')
  }
  for (const name of ['NotReadableError', 'SecurityError', 'TypeError']) {
    navigator.mediaDevices.getDisplayMedia = (async () => { throw Object.assign(new Error('no'), { name }) }) as typeof navigator.mediaDevices.getDisplayMedia
    await expect(browserScreenshot.grab()).rejects.toBe('failed')
  }
})

it('reports the shared display gate support', () => {
  expect(browserScreenshot.support()).toBe('ok')
})

it('writes no stored key and makes no request of its own', async () => {
  const before = JSON.stringify({ l: { ...localStorage }, s: { ...sessionStorage } })
  const requestsBefore = performance.getEntriesByType('resource').length
  const stream = paintedStream()
  stub(() => stream)
  const frame = await browserScreenshot.grab()
  await frame.crop({ x: 0, y: 0, width: 8, height: 8 })
  // No resource entry was created by the device (it names no request API at all:
  // the lint override for this file forbids fetch/XHR/WebSocket/sendBeacon).
  expect(performance.getEntriesByType('resource').length).toBe(requestsBefore)
  expect(JSON.stringify({ l: { ...localStorage }, s: { ...sessionStorage } })).toBe(before)
})
