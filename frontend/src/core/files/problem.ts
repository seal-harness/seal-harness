import type { ApiError } from '../api/client'

/**
 * Why the Files page couldn't show or fetch something, in words:
 * - `off`: the gateway has the file explorer switched off; trying again won't help.
 * - `blocked`: a location Seal never shows (keys, its own state).
 * - `denied`: the system refused to let Seal read it.
 * - `missing`: it isn't there (any more).
 * - `unreachable`: no answer; trying again may help.
 * - `machine`: the execution machine did not answer, so Seal could not look.
 *   Nothing is known about the path: this is not a refusal, and a retry may
 *   well work. Distinct from `blocked`/`denied`, which say the location is
 *   off limits and make "Try again" pointless.
 * - `other`: anything else, said by its status. The gateway's own words are
 *   never shown: they can name hosts, keys and paths beyond the one asked for.
 */
export type Problem = { kind: 'off' | 'blocked' | 'denied' | 'missing' | 'unreachable' | 'machine' | 'other'; text: string }

export function problemOf(e: ApiError): Problem {
  if (e.status === 403 && e.message.startsWith('file explorer disabled')) {
    return { kind: 'off', text: 'Files are switched off on this Seal (gateway setting file_explorer_enabled).' }
  }
  if (e.status === 403 && e.message === 'blocked_path') return { kind: 'blocked', text: "Seal doesn't show this location." }
  if (e.status === 403) return { kind: 'denied', text: "Seal isn't allowed to read this location." }
  if (e.status === 404) return { kind: 'missing', text: "This isn't there any more." }
  if (e.kind === 'unknown') return { kind: 'unreachable', text: "Couldn't reach Seal." }
  // 502 is the gateway saying it could not get an answer from the execution
  // machine (a remote machine the file explorer reaches over SSH). Nothing is
  // known about the path, so this must not read as a refusal.
  if (e.status === 502) return { kind: 'machine', text: "Seal couldn't reach the execution machine." }
  return { kind: 'other', text: otherText(e) }
}

function otherText(e: ApiError): string {
  if (e.kind === 'signed-out') return 'Sign in again.'
  if (e.status === undefined) return "Seal's answer couldn't be read."
  if (e.status === 400) return "Seal couldn't use this path."
  if (e.status >= 500) return `Seal couldn't read this (server error ${e.status}).`
  return `Seal refused this (HTTP ${e.status}).`
}
