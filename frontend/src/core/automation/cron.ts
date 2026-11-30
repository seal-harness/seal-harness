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

const PARTS = [
  { name: 'minute', lo: 0, hi: 59 },
  { name: 'hour', lo: 0, hi: 23 },
  { name: 'day of the month', lo: 1, hi: 31 },
  { name: 'month', lo: 1, hi: 12 },
  { name: 'day of the week', lo: 0, hi: 7 },
] as const

const NTH = ['first', 'second', 'third', 'fourth', 'fifth']

const cap = (s: string) => s.charAt(0).toUpperCase() + s.slice(1)

function partProblem(part: string, i: number): string | null {
  const { name, lo, hi } = PARTS[i]!
  const which = `The ${NTH[i]} part is the ${name}`
  if (!/^[\d*,/-]+$/.test(part)) return `${which}. Use only digits, *, -, / and commas there; it is "${part}".`
  for (const item of part.split(',')) {
    const m = /^(\*|(\d+)(?:-(\d+))?)(?:\/(\d+))?$/.exec(item)
    if (!m) return `${which}, and "${item}" isn't a number, a range like 1-5, * or a step like */15.`
    const [, , a, b, step] = m
    for (const v of [a, b]) {
      if (v !== undefined && (Number(v) < lo || Number(v) > hi)) {
        return `${cap(name)} must be between ${lo} and ${hi}. ${which}, and it is ${v}.`
      }
    }
    if (a !== undefined && b !== undefined && Number(a) > Number(b)) return `${which}, and the range ${a}-${b} runs backwards. Put the smaller number first.`
    if (step !== undefined && Number(step) < 1) return `${which}, and a step after / must be 1 or more.`
  }
  return null
}

/**
 * Why the schedule text can't be used, or null. This catches mistakes
 * before anything is sent; the gateway still has the final word. Text
 * starting with @ is left to the gateway.
 */
export function scheduleProblem(text: string): string | null {
  const t = text.trim()
  if (!t) return 'Add a schedule.'
  if (t.startsWith('@')) return null
  const parts = t.split(/\s+/)
  if (parts.length !== 5) {
    return `A schedule has five parts separated by spaces: minute, hour, day of the month, month and day of the week. This has ${parts.length}.`
  }
  for (const [i, p] of parts.entries()) {
    const problem = partProblem(p, i)
    if (problem) return problem
  }
  return null
}

/** The plain choices of the schedule helper. */
export type HelperChoice = {
  often: 'day' | 'weekdays' | 'week' | 'month' | 'hours'
  /** 24-hour time, HH:MM. For `hours` only the minutes count. */
  time: string
  /** 0 is Sunday. */
  weekday: number
  monthDay: number
  everyHours: number
}

export const DEFAULT_CHOICE: HelperChoice = { often: 'day', time: '09:00', weekday: 1, monthDay: 1, everyHours: 6 }

const TIME = /^([01]?\d|2[0-3]):([0-5]\d)$/

/** Why the helper's time can't be used, or null. */
export function timeProblem(time: string): string | null {
  return TIME.test(time.trim()) ? null : 'Use 24-hour time with a colon, such as 03:00 or 17:30.'
}

/** The schedule text for the helper's choices, or null while the time is wrong. */
export function buildSchedule(c: HelperChoice): string | null {
  const m = TIME.exec(c.time.trim())
  if (!m) return null
  const hour = Number(m[1])
  const minute = Number(m[2])
  switch (c.often) {
    case 'day': return `${minute} ${hour} * * *`
    case 'weekdays': return `${minute} ${hour} * * 1-5`
    case 'week': return `${minute} ${hour} * * ${c.weekday}`
    case 'month': return `${minute} ${hour} ${c.monthDay} * *`
    case 'hours': return `${minute} */${c.everyHours} * * *`
  }
}

/** The helper's choices for a schedule it could have written, so it opens where the form is. */
export function readChoice(text: string): HelperChoice | null {
  const parts = text.trim().split(/\s+/)
  if (parts.length !== 5 || parts[3] !== '*') return null
  const [mi = '', ho = '', dom = '', , dow = ''] = parts
  const minute = whole(mi, 59)
  if (minute === null) return null
  const hours = /^\*\/(\d{1,2})$/.exec(ho)
  if (hours && dom === '*' && dow === '*') {
    const n = Number(hours[1])
    return n >= 1 && n <= 12 ? { ...DEFAULT_CHOICE, often: 'hours', time: `00:${two(minute)}`, everyHours: n } : null
  }
  const hour = whole(ho, 23)
  if (hour === null) return null
  const base = { ...DEFAULT_CHOICE, time: `${two(hour)}:${two(minute)}` }
  if (dom === '*' && dow === '*') return { ...base, often: 'day' }
  if (dom === '*' && dow === '1-5') return { ...base, often: 'weekdays' }
  const day = whole(dow, 6)
  if (dom === '*' && day !== null) return { ...base, often: 'week', weekday: day }
  const date = whole(dom, 31)
  if (dow === '*' && date !== null && date >= 1) return { ...base, often: 'month', monthDay: date }
  return null
}
