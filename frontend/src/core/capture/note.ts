import type { LastAction } from '../bugreport/action'
import type { RecordingSupport } from '../recording/recorder'

/** What the band can say about a machine: only the three states that speak. */
export type NoteState =
  | { s: 'idle' | 'pick' | 'frozen' | 'ready' | 'recording' }
  | { s: 'unavailable'; why: RecordingSupport }
  | { s: 'failed'; why: string }

export type Note = { text: string; tone: 'warn' | 'plain' }

/**
 * The one sentence under the header, for whichever capture the person pressed
 * last. One band, one sentence — the action names it, so a screenshot never says
 * "Recording".
 *
 * `address` is the page's origin (scheme, host and port only): it is what the
 * sentence needs and can carry neither a fragment nor a path.
 */
export function note(action: LastAction, state: NoteState, address: string): Note | null {
  const shot = action === 'screenshot'
  if (state.s === 'unavailable') {
    if (state.why === 'insecure') {
      return {
        text: `${shot ? 'Screenshot' : 'Recording'} needs https:// or localhost. This page is at ${address}.`,
        tone: 'warn',
      }
    }
    return {
      text: shot ? "This browser can't take a screenshot." : "This browser can't record video.",
      tone: 'warn',
    }
  }
  if (state.s === 'failed') {
    return { text: shot ? 'Nothing was captured.' : 'Nothing was recorded.', tone: 'plain' }
  }
  return null
}
