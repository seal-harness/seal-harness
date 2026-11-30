// Plain-word readings of the five-part schedule text the gateway runs on:
// minute, hour, day of the month, month, day of the week.

const DAYS = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday']

const whole = (part: string, max: number): number | null =>
  /^\d{1,2}$/.test(part) && Number(part) <= max ? Number(part) : null

const two = (n: number) => String(n).padStart(2, '0')

function ordinal(n: number): string {
  if (n % 100 >= 11 && n % 100 <= 13) return `${n}th`
  return `${n}${({ 1: 'st', 2: 'nd', 3: 'rd' } as Record<number, string>)[n % 10] ?? 'th'}`
}

/**
 * The schedule in plain words, such as "Every day at 03:00", for the common
 * shapes; null for anything else, which is then shown as written.
 */
export function describeSchedule(text: string): string | null {
  const parts = text.trim().split(/\s+/)
  if (parts.length !== 5) return null
  const [mi = '', ho = '', dom = '', mon = '', dow = ''] = parts
  const minute = whole(mi, 59)
  const hour = whole(ho, 23)
  if (mon !== '*') return null
  const every = /^\*\/(\d{1,2})$/
  if (dom === '*' && dow === '*') {
    if (minute !== null && hour !== null) return `Every day at ${two(hour)}:${two(minute)}`
    if (minute !== null && ho === '*') return `Every hour at ${two(minute)} minutes past`
    const hours = every.exec(ho)
    if (minute !== null && hours) return `Every ${Number(hours[1])} hours, at ${two(minute)} minutes past`
    const minutes = every.exec(mi)
    if (minutes && ho === '*') return `Every ${Number(minutes[1])} minutes`
    return null
  }
  if (minute === null || hour === null) return null
  const at = `${two(hour)}:${two(minute)}`
  if (dom === '*' && dow === '1-5') return `Every weekday at ${at}`
  const day = whole(dow, 7)
  if (dom === '*' && day !== null) return `Every ${DAYS[day]} at ${at}`
  const date = whole(dom, 31)
  if (dow === '*' && date !== null && date >= 1) return `On the ${ordinal(date)} of every month at ${at}`
  return null
}
