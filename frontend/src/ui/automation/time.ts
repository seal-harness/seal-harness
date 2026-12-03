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
