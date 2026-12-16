/**
 * The name a recording is saved under: `seal-recording-2026-12-07-140233.webm`.
 *
 * `ms` is when the recording started — the moment the person pressed Record and
 * picked a window — not when it was saved, so the name matches what it shows.
 * Local time, to the second.
 */
export function fileName(ms: number, type: string): string {
  const d = new Date(ms)
  const pad = (n: number) => String(n).padStart(2, '0')
  const stamp = `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}-${pad(d.getHours())}${pad(d.getMinutes())}${pad(d.getSeconds())}`
  return `seal-recording-${stamp}.${extension(type)}`
}

/**
 * The extension for a recorded type. Only the browser's own WebM container is
 * understood; anything else keeps `.webm` rather than inventing a suffix that
 * no player would open, and the preview says it may not play.
 */
function extension(type: string): string {
  return /^video\/webm\b/i.test(type) ? 'webm' : 'webm'
}
