/** A file size as people read it: "2.1 kB". Empty when unknown. */
export function formatSize(bytes: number | null): string {
  if (bytes === null) return ''
  if (bytes < 1000) return `${bytes} B`
  if (bytes < 1_000_000) return `${(bytes / 1000).toFixed(1)} kB`
  if (bytes < 1_000_000_000) return `${(bytes / 1_000_000).toFixed(1)} MB`
  return `${(bytes / 1_000_000_000).toFixed(1)} GB`
}

const pad = (n: number) => String(n).padStart(2, '0')
const dayStart = (ms: number) => { const d = new Date(ms); return new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime() }

/** When a file changed, in local time: "Today 14:08", "Yesterday", "5 days ago"; a future time as a full date. */
export function formatModified(nowMs: number, iso: string | null): string {
  const ms = iso ? Date.parse(iso) : NaN
  if (Number.isNaN(ms)) return ''
  // A time still to come (a clock set differently) is given as it is.
  if (ms > nowMs) return new Date(ms).toLocaleString()
  const days = Math.round((dayStart(nowMs) - dayStart(ms)) / 86_400_000)
  if (days <= 0) { const d = new Date(ms); return `Today ${pad(d.getHours())}:${pad(d.getMinutes())}` }
  return days === 1 ? 'Yesterday' : `${days} days ago`
}

/** A clock time in local time: "14:08". */
export function formatClock(ms: number): string {
  const d = new Date(ms)
  return `${pad(d.getHours())}:${pad(d.getMinutes())}`
}

/** A size on the Files page, counted in 1024s as it always was there: "2.1 KB". Empty when unknown. */
export function formatFileSize(bytes: number | null): string {
  if (bytes === null) return ''
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 ** 2) return `${(bytes / 1024).toFixed(1)} KB`
  if (bytes < 1024 ** 3) return `${(bytes / 1024 ** 2).toFixed(1)} MB`
  return `${(bytes / 1024 ** 3).toFixed(1)} GB`
}

/** When a file changed on the Files page: the full local date and time. Empty when unknown. */
export function formatFileTime(iso: string | null): string {
  const ms = iso ? Date.parse(iso) : NaN
  return Number.isNaN(ms) ? '' : new Date(ms).toLocaleString()
}

/**
 * When a file changed, short enough for a column of the file list: "09:05"
 * today, "30 Nov" earlier this year, "2/1/25" before (or still to come), in
 * local time and the browser's own order. Empty when unknown.
 */
export function formatFileDate(nowMs: number, iso: string | null): string {
  const ms = iso ? Date.parse(iso) : NaN
  if (Number.isNaN(ms)) return ''
  const d = new Date(ms)
  const now = new Date(nowMs)
  if (ms <= nowMs && dayStart(ms) === dayStart(nowMs)) return `${pad(d.getHours())}:${pad(d.getMinutes())}`
  if (ms <= nowMs && d.getFullYear() === now.getFullYear()) return d.toLocaleDateString(undefined, { day: 'numeric', month: 'short' })
  return d.toLocaleDateString(undefined, { day: 'numeric', month: 'numeric', year: '2-digit' })
}

/** The name the first part of a file is saved under, in the Files page's units: "data.bin.256.0 MB-of-3.0 GB.partial". */
export const partialName = (name: string, saved: number, total: number): string =>
  `${name}.${formatFileSize(saved)}-of-${formatFileSize(total)}.partial`
