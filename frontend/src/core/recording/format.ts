/**
 * The name a capture is saved under:
 * `seal-recording-2026-12-07-140233.webm` / `seal-screenshot-2026-12-07-140233.png`.
 *
 * `at` is when the capture started — the moment the person pressed the menu
 * item and picked a window — not when it was saved, so the name matches what it
 * shows. Local time, to the second.
 */
export type CaptureKind = 'image' | 'video'

export function fileName(at: number, kind: CaptureKind, type: string): string {
  const d = new Date(at)
  const pad = (n: number) => String(n).padStart(2, '0')
  const stamp = `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}-${pad(d.getHours())}${pad(d.getMinutes())}${pad(d.getSeconds())}`
  const prefix = kind === 'image' ? 'seal-screenshot' : 'seal-recording'
  return `${prefix}-${stamp}.${extension(kind, type)}`
}

/**
 * The extension for a captured type: a per-kind allowlist, never derived from
 * the MIME string, so no type value can put a separator or `..` into a name.
 */
const KNOWN: Record<CaptureKind, { type: RegExp; ext: string }[]> = {
  image: [{ type: /^image\/png\b/i, ext: 'png' }],
  video: [{ type: /^video\/webm\b/i, ext: 'webm' }],
}

function extension(kind: CaptureKind, type: string): string {
  const known = KNOWN[kind].find((k) => k.type.test(type))
  return known ? known.ext : kind === 'image' ? 'png' : 'webm'
}
