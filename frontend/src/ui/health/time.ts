const two = (n: number) => String(n).padStart(2, '0')
const dayStart = (d: Date) => new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime()

/** When a failure happened, in this browser's time zone: "today 03:02", "yesterday 18:40" or "2 Nov 11:20". */
export function whenText(iso: string, nowMs: number): string {
  const ms = Date.parse(iso)
  if (Number.isNaN(ms)) return ''
  const d = new Date(ms)
  const clock = `${two(d.getHours())}:${two(d.getMinutes())}`
  const days = Math.round((dayStart(new Date(nowMs)) - dayStart(d)) / 86_400_000)
  if (days === 0) return `today ${clock}`
  if (days === 1) return `yesterday ${clock}`
  return `${d.toLocaleDateString('en-GB', { day: 'numeric', month: 'short' })} ${clock}`
}

/** Just the clock, for "As of 14:21". */
export function clockText(ms: number): string {
  const d = new Date(ms)
  return `${two(d.getHours())}:${two(d.getMinutes())}`
}

/** When something happened, as a phrase: "at 14:05", "yesterday at 18:40" or "on 2 Nov at 11:20". */
export function atText(iso: string, nowMs: number): string {
  const when = whenText(iso, nowMs)
  const cut = when.lastIndexOf(' ')
  if (cut < 0) return ''
  const day = when.slice(0, cut)
  const clock = when.slice(cut + 1)
  return day === 'today' ? `at ${clock}` : day === 'yesterday' ? `yesterday at ${clock}` : `on ${day} at ${clock}`
}
