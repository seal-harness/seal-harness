import type { RecordingBytes, RecordingDevice, RecordingHandle, RecordingSupport, StartRefusal } from '../../core/recording/recorder'

/** How often the recorder emits a chunk. Without one, a stop that times out yields nothing. */
export const TIMESLICE_MS = 1000

/** How long to wait for the encoder's last chunk before settling with what there is. */
export const STOP_DEADLINE_MS = 2000

/** The types tried, best first. The first the browser supports is used. */
const TYPES = ['video/webm;codecs=vp9', 'video/webm;codecs=vp8', 'video/webm']

function supportedType(): string | undefined {
  for (const t of TYPES) if (MediaRecorder.isTypeSupported(t)) return t
  return undefined
}

/** Stop every track: the browser's sharing indicator must never outlive the recording. */
function stopTracks(stream: MediaStream) {
  for (const t of stream.getTracks()) t.stop()
}

/**
 * The browser's screen capture. The only place `getDisplayMedia` and
 * `MediaRecorder` appear, as `passkeyDevice.ts` is the only place
 * `navigator.credentials` does.
 *
 * Every exit stops the tracks: the picker's rejection, a stop, the track ending
 * by itself, an encoder error, and a stop that does not settle within
 * `STOP_DEADLINE_MS`. Tracks left running are the failure where the browser keeps
 * sharing after the app says it stopped.
 */
export const browserRecording: RecordingDevice = {
  support(): RecordingSupport {
    if (window.isSecureContext !== true) return 'insecure'
    if (typeof navigator.mediaDevices?.getDisplayMedia !== 'function') return 'unsupported'
    if (typeof MediaRecorder === 'undefined') return 'unsupported'
    return 'ok'
  },

  async start(): Promise<RecordingHandle> {
    let stream: MediaStream
    try {
      // No audio: it is never asked for, rather than stripped afterwards.
      stream = await navigator.mediaDevices.getDisplayMedia({ video: true, audio: false })
    } catch (e) {
      // A dismissed picker and a refused permission are the same error to the
      // page, so both are `dismissed`. A block at the browser or policy level is
      // `failed`. The browser's own words can name the picked window: never kept.
      const name = (e as { name?: string } | null)?.name
      const why: StartRefusal = name === 'NotAllowedError' || name === 'AbortError' ? 'dismissed' : 'failed'
      throw why
    }

    const mimeType = supportedType()
    let recorder: MediaRecorder
    try {
      recorder = mimeType ? new MediaRecorder(stream, { mimeType }) : new MediaRecorder(stream)
    } catch {
      stopTracks(stream)
      throw 'failed' as const
    }

    const chunks: Blob[] = []
    let endedFirst = false
    const endedFns: (() => void)[] = []
    let settled = false
    let deadline: ReturnType<typeof setTimeout> | null = null

    const end = () => {
      if (endedFirst) return
      endedFirst = true
      stopTracks(stream)
      const fns = endedFns.splice(0, endedFns.length)
      fns.forEach((fn) => fn())
    }

    recorder.addEventListener('dataavailable', (e) => { if (e.data.size > 0) chunks.push(e.data) })
    recorder.addEventListener('error', end)
    // The track ending (Stop sharing, the window closed) is the person's own end.
    for (const t of stream.getTracks()) t.addEventListener('ended', end)

    const handle: RecordingHandle = {
      stop() {
        return new Promise<RecordingBytes>((resolve) => {
          const settle = () => {
            if (settled) return
            settled = true
            if (deadline !== null) clearTimeout(deadline)
            // Whatever has arrived, the tracks stop here: a hung encoder must not
            // leave the browser sharing after the app says it stopped.
            stopTracks(stream)
            const type = mimeType ?? 'video/webm'
            resolve({ bytes: new Blob(chunks, { type }), type })
          }
          if (recorder.state === 'inactive') { settle(); return }
          recorder.addEventListener('stop', settle, { once: true })
          deadline = setTimeout(settle, STOP_DEADLINE_MS)
          try { recorder.stop() } catch { settle() }
        })
      },
      onEnded(fn) {
        if (endedFirst) { fn(); return () => {} }
        endedFns.push(fn)
        return () => { const at = endedFns.indexOf(fn); if (at >= 0) endedFns.splice(at, 1) }
      },
    }

    try {
      recorder.start(TIMESLICE_MS)
    } catch {
      stopTracks(stream)
      throw 'failed' as const
    }
    return handle
  },
}
