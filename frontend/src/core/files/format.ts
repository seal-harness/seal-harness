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

/** When a file changed, in local time: "Today 14:08", "Yesterday", "5 days ago". */
export function formatModified(nowMs: number, iso: string | null): string {
  const ms = iso ? Date.parse(iso) : NaN
  if (Number.isNaN(ms)) return ''
  const days = Math.round((dayStart(nowMs) - dayStart(ms)) / 86_400_000)
  if (days <= 0) { const d = new Date(ms); return `Today ${pad(d.getHours())}:${pad(d.getMinutes())}` }
  return days === 1 ? 'Yesterday' : `${days} days ago`
}

/** A clock time in local time: "14:08". */
export function formatClock(ms: number): string {
  const d = new Date(ms)
  return `${pad(d.getHours())}:${pad(d.getMinutes())}`
}
