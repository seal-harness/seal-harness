/**
 * Keyboard reading in the transcript: which key does what. Keys are never
 * taken while the reader types in a field, nor with Ctrl, Alt or Meta.
 */

export type ReadingKey = 'next' | 'previous' | 'first' | 'last' | 'pageUp' | 'pageDown' | 'question' | 'mine'

const KEYS: Record<string, ReadingKey> = {
  ArrowDown: 'next',
  ArrowUp: 'previous',
  Home: 'first',
  End: 'last',
  PageUp: 'pageUp',
  PageDown: 'pageDown',
  q: 'question',
  Q: 'question',
  y: 'mine',
  Y: 'mine',
}

export function readingKey(key: string, mods: { ctrl: boolean; alt: boolean; meta: boolean }, typing: boolean): ReadingKey | null {
  if (typing || mods.ctrl || mods.alt || mods.meta) return null
  return KEYS[key] ?? null
}

/** The transcript's description for assistive technology. */
export const READING_KEYS_HELP =
  'Up and Down arrows move between messages. Home and End go to the first and the last. Page Up and Page Down scroll by a screen. Q goes to the open question, Y to your last message.'

/** The row after or before `key`, staying at the ends. */
export function stepRow(keys: readonly string[], key: string | null, by: 1 | -1): string | null {
  if (keys.length === 0) return null
  const at = key === null ? -1 : keys.indexOf(key)
  if (at < 0) return keys[keys.length - 1] ?? null
  return keys[Math.min(keys.length - 1, Math.max(0, at + by))] ?? null
}
