const two = (n: number) => String(n).padStart(2, '0')

const dayStart = (d: Date) => new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime()

/**
 * A run time in this browser's time zone: "Today 03:00", "Tomorrow 03:00",
 * "Yesterday 03:00", or "Mon 1 Dec, 03:00". Null for a missing or unreadable time.
 */
export function runTime(iso: string | null | undefined, nowMs: number): string | null {
  const ms = iso ? Date.parse(iso) : NaN
  if (Number.isNaN(ms)) return null
  const d = new Date(ms)
  const clock = `${two(d.getHours())}:${two(d.getMinutes())}`
  const days = Math.round((dayStart(d) - dayStart(new Date(nowMs))) / 86_400_000)
  if (days === 0) return `Today ${clock}`
  if (days === 1) return `Tomorrow ${clock}`
  if (days === -1) return `Yesterday ${clock}`
  const date = d.toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short' }).replace(',', '')
  return `${date}, ${clock}`
}

/** A run time in the middle of a sentence: "today 03:00". */
export const inSentence = (t: string): string => t.replace(/^(Today|Tomorrow|Yesterday)/, (w) => w.toLowerCase())

/** A date and time in this browser's time zone, always with the date: "Tue 1 Dec, 03:00". Null for an unreadable time. */
export function dateTime(iso: string): string | null {
  const ms = Date.parse(iso)
  if (Number.isNaN(ms)) return null
  const d = new Date(ms)
  const date = d.toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short' }).replace(',', '')
  return `${date}, ${two(d.getHours())}:${two(d.getMinutes())}`
}
