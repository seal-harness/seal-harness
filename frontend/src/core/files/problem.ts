import type { ApiError } from '../api/client'

/**
 * Why the Files page couldn't show or fetch something, in words:
 * - `off`: the gateway has the file explorer switched off; trying again won't help.
 * - `blocked`: a location Seal never shows (keys, its own state).
 * - `denied`: the system refused to let Seal read it.
 * - `missing`: it isn't there (any more).
 * - `unreachable`: no answer; trying again may help.
 * - `other`: anything else, with the gateway's own words.
 */
export type Problem = { kind: 'off' | 'blocked' | 'denied' | 'missing' | 'unreachable' | 'other'; text: string }

export function problemOf(e: ApiError): Problem {
  if (e.status === 403 && e.message.startsWith('file explorer disabled')) {
    return { kind: 'off', text: 'Files are switched off on this Seal (gateway setting file_explorer_enabled).' }
  }
  if (e.status === 403 && e.message === 'blocked_path') return { kind: 'blocked', text: "Seal doesn't show this location." }
  if (e.status === 403) return { kind: 'denied', text: "Seal isn't allowed to read this location." }
  if (e.status === 404) return { kind: 'missing', text: "This isn't there any more." }
  if (e.kind === 'unknown') return { kind: 'unreachable', text: "Couldn't reach Seal." }
  return { kind: 'other', text: e.message }
}
