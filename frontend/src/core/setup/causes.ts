/**
 * The fixed sentence for each failure cause code. A report words a cause
 * only from its code, never from text the server sent, so nothing a
 * failure said can reach the screen.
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
