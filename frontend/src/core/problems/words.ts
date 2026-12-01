import type { ProblemItem, StartedBy } from '../api/problems'

/**
 * The fixed sentence for each cause code. The page words a problem only
 * from its code, never from text the server sent, so nothing a failure
 * said can reach the screen.
 */
const CAUSES: Record<string, string> = {
  'unicode': 'Invalid UTF-8 in tool output',
  'no-space': 'Out of disk space',
  'too-many-files': 'Out of open file handles',
  'transcript-dead': 'The session transcript became unavailable',
  'provider-unresolved': 'The model provider could not be resolved',
  'provider-rate-limited': 'The provider refused the request: too many requests',
  'provider-key-rejected': 'The provider refused the API key',
  'provider-timeout': 'The provider did not answer in time',
  'provider-unreachable': 'The provider could not be reached',
  'reply-broke-off': 'The reply broke off',
  'provider-error': 'The provider returned an error',
  'unusable-response': 'The model returned an unusable response',
  'interrupted': 'The turn was cut off when Seal stopped',
  'other': 'An internal error stopped the turn',
  'schedule-start-failed': 'The schedule could not start its run',
  'schedule-interrupted': 'The run was cut off when Seal stopped',
  'schedule-switched-off': 'The schedule was switched off after repeated failures',
}

export function causeSentence(code: string): string {
  return CAUSES[code] ?? 'A failure this app does not recognise'
}

/** Whether the code is one this app has a sentence for. */
export const knownCause = (code: string): boolean => code in CAUSES

/** How a problem started, worded only from what Seal recorded; nothing when it wasn't recorded. */
export function startedByText(s: StartedBy): string | null {
  switch (s) {
    case 'web': return 'Started in the web app'
    case 'schedule': return 'Started by a schedule'
    case 'channel': return 'Started from a chat channel'
    case 'background': return 'Started by a background agent'
    case 'unknown': return null
  }
}

const SOURCE_PLURAL: Record<string, string> = {
  session: 'sessions',
  schedule: 'schedules',
  channel: 'channels',
  clone: 'repository clones',
}

/** Every kind of failure the page could name, in the order it names them. */
const ALL_SOURCES = ['session', 'schedule', 'channel', 'clone']

function joinAnd(parts: string[], word = 'and'): string {
  if (parts.length <= 1) return parts.join('')
  return `${parts.slice(0, -1).join(', ')} ${word} ${parts[parts.length - 1]}`
}

/** The kinds of failure the server records, in words: "sessions and schedules". Unknown kinds are left out. */
export function sourcesText(sources: readonly string[], word = 'and'): string {
  return joinAnd(ALL_SOURCES.filter((s) => sources.includes(s)).map((s) => SOURCE_PLURAL[s]!), word)
}

/** The kinds of failure the server doesn't record, background agents always among them. */
export function notCoveredText(sources: readonly string[]): string {
  const missing = ALL_SOURCES.filter((s) => !sources.includes(s)).map((s) => `${s === 'clone' ? 'repository clone' : s} failures`)
  return joinAnd([...missing, 'failures inside background agents']).replace(/^./, (c) => c.toUpperCase())
}

/**
 * What failed, as the card names it: "Schedule: nightly", or "Session: Fix
 * the build" with the session's title from the session list. The page may
 * show names; a report may not.
 */
export function sourceText(item: ProblemItem, sessionTitle?: string): string {
  const kind = item.source.kind === 'schedule' ? 'Schedule' : item.source.kind === 'session' ? 'Session' : 'Source'
  const name = item.source.label ?? (item.source.kind === 'session' ? sessionTitle : undefined)
  return name ? `${kind}: ${name}` : kind
}

/** "happened 3 times"; nothing for a failure that happened once. */
export function timesText(count: number): string | null {
  return count > 1 ? `happened ${count} times` : null
}
