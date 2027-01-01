import type { RecordingSupport, StartRefusal } from '../../core/recording/recorder'

/**
 * The browser's display-capture gate, shared by the video recorder and the
 * screenshot device so the two cannot drift: the same secure-context rule, the
 * same refusal mapping, and never the browser's own error text (which can name
 * the picked window).
 *
 * The one place `isSecureContext` and `getDisplayMedia` are inspected.
 */
export function displaySupport(): RecordingSupport {
  if (window.isSecureContext !== true) return 'insecure'
  if (typeof navigator.mediaDevices?.getDisplayMedia !== 'function') return 'unsupported'
  return 'ok'
}

/**
 * Why a `getDisplayMedia` rejection ended without a capture. A dismissed picker
 * and a refused permission are the same error to the page, so both are
 * `dismissed`; a block at the browser or policy level is `failed`.
 */
export function refusalOf(e: unknown): StartRefusal {
  const name = (e as { name?: string } | null)?.name
  return name === 'NotAllowedError' || name === 'AbortError' ? 'dismissed' : 'failed'
}
