/**
 * React binding for the incremental transcript-to-messages renderer in
 * `core/transcript/rows.ts`. Each session keeps its own renderer, so
 * switching back to a session processes only the entries it gained.
 */

import { useMemo, useRef } from 'react'
import type { Message, TranscriptEntry } from '../types'
import { rendererFor, resetRenderersForTests } from '../core/transcript/rows'

export function useTranscriptMessages(
  entries: TranscriptEntry[],
  sessionId: string | null,
): Message[] {
  const renderer = sessionId !== null ? rendererFor(sessionId) : null
  // Preserve the last computed messages across null-session transitions
  // so the transcript doesn't flicker to empty when sessionId briefly
  // becomes null during a session switch.
  const lastMsgsRef = useRef<Message[]>([])

  return useMemo(() => {
    if (renderer === null) {
      // sessionId is null — return the last computed messages to avoid
      // a flicker to empty. The ChatArea is typically not visible when
      // no session is selected (composer or harness controls are shown).
      return lastMsgsRef.current
    }
    const msgs = renderer.update(entries, sessionId!)
    lastMsgsRef.current = msgs
    return msgs
  }, [entries, renderer, sessionId])
}

/** Reset the global renderer cache. Test-only — clears all cached
 *  renderers so tests start with a clean state. */
export function _resetRendererCacheForTests(): void {
  resetRenderersForTests()
}
