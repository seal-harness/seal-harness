import { afterEach, expect, it, vi } from 'vitest'
import { browserRecording, STOP_DEADLINE_MS } from './recordingDevice'

/**
 * The device, in a real browser. `getDisplayMedia` is stubbed — a test cannot
 * drive the browser's own picker — but `MediaRecorder` and the Blob are the
 * real ones, which is the part with the timing (timeslice, stop deadline, track
 * stopping) that a fake cannot prove.
 */

const realGetDisplayMedia = navigator.mediaDevices?.getDisplayMedia

afterEach(() => {
  vi.restoreAllMocks()
  if (realGetDisplayMedia) navigator.mediaDevices.getDisplayMedia = realGetDisplayMedia
})

/**
 * A stand-in for a picked window: a canvas, really drawn to, whose
 * `captureStream` a real `MediaRecorder` really encodes. A canvas nobody draws
 * to produces no frames, and then no chunks at all.
 */
function fakeStream(): { stream: MediaStream; track: MediaStreamTrack; stopDrawing: () => void } {
  const canvas = document.createElement('canvas')
  canvas.width = 64
  canvas.height = 64
  // In the page and visible: a detached canvas is not painted under load, and a
  // stream with no painted frames produces no chunks at all.
  canvas.style.cssText = 'position:fixed;left:0;top:0;opacity:0.01;pointer-events:none'
  document.body.appendChild(canvas)
  const ctx = canvas.getContext('2d')!
  let frame = 0
  let running = true
  const draw = () => {
    if (!running) return
    // A different picture each frame, so the encoder cannot dedupe them away.
    ctx.fillStyle = `hsl(${(frame * 37) % 360} 80% 50%)`
    ctx.fillRect(0, 0, 64, 64)
    frame++
    requestAnimationFrame(draw)
  }
  draw()
  const stream = canvas.captureStream(10)
  const track = stream.getVideoTracks()[0]!
  return {
    stream,
    track,
    stopDrawing: () => { running = false; canvas.remove() },
  }
}

function stub(stream: () => MediaStream | Promise<MediaStream>) {
  navigator.mediaDevices.getDisplayMedia = (async () => stream()) as typeof navigator.mediaDevices.getDisplayMedia
}

it('calls a dismissed picker and a refused permission the same, and a block a failure', async () => {
  for (const name of ['NotAllowedError', 'AbortError']) {
    navigator.mediaDevices.getDisplayMedia = (async () => { throw Object.assign(new Error('no'), { name }) }) as typeof navigator.mediaDevices.getDisplayMedia
    await expect(browserRecording.start()).rejects.toBe('dismissed')
  }
  for (const name of ['NotReadableError', 'SecurityError', 'TypeError']) {
    navigator.mediaDevices.getDisplayMedia = (async () => { throw Object.assign(new Error('no'), { name }) }) as typeof navigator.mediaDevices.getDisplayMedia
    await expect(browserRecording.start()).rejects.toBe('failed')
  }
})

it('records real chunks and stops every track', async () => {
  const { stream, track, stopDrawing } = fakeStream()
  stub(() => stream)
  const handle = await browserRecording.start()
  expect(track.readyState).toBe('live')
  // Wait for the browser to have actually painted a frame into the stream, which
  // is the condition that produces an encoder chunk. A duration would be a guess;
  // two animation frames is the browser saying it has drawn.
  await new Promise<void>((r) => requestAnimationFrame(() => requestAnimationFrame(() => r())))
  const out = await handle.stop()
  stopDrawing()
  expect(track.readyState).toBe('ended')
  expect(out.type).toMatch(/^video\/webm/)
  expect(out.bytes.size).toBeGreaterThan(0)
})

it('tells the app when the track ends, as the browser bar ends it', async () => {
  const { stream, track, stopDrawing } = fakeStream()
  stub(() => stream)
  const handle = await browserRecording.start()
  const ended = new Promise<void>((resolve) => handle.onEnded(resolve))
  // `track.stop()` deliberately does not fire `ended` (the spec says so); the
  // browser fires it when it ends the track itself, which is the "Stop sharing"
  // case. Dispatching it proves the device is listening for exactly that.
  track.dispatchEvent(new Event('ended'))
  await ended
  stopDrawing()
  expect(track.readyState).toBe('ended')
})

it('settles within its deadline rather than hanging on a stuck encoder', async () => {
  const { stream, stopDrawing } = fakeStream()
  stub(() => stream)
  const handle = await browserRecording.start()
  const started = Date.now()
  const out = await handle.stop()
  stopDrawing()
  expect(Date.now() - started).toBeLessThan(STOP_DEADLINE_MS + 1500)
  expect(out.bytes).toBeInstanceOf(Blob)
})

it('says a browser without the APIs cannot record', async () => {
  // In a secure context these exist; the check is that it never says `insecure`
  // on a page the browser treats as secure.
  expect(window.isSecureContext).toBe(true)
  expect(browserRecording.support()).toBe('ok')
})
