/**
 * How the Files page shows a file, decided from its name. The image list
 * is the gateway's: it serves these, and only these, for drawing.
 */

export type PreviewKind = 'image' | 'markdown' | 'json' | 'text'

const IMAGES = new Set(['png', 'jpg', 'jpeg', 'gif', 'webp', 'avif', 'bmp', 'ico', 'svg'])
const MARKDOWN = new Set(['md', 'markdown'])

/** The gateway sends at most this much of a file's text. */
export const TEXT_PREVIEW_LIMIT = 128 * 1024

/** The gateway refuses to draw an image larger than this. */
export const IMAGE_PREVIEW_LIMIT = 32 * 1024 * 1024

/** The extension, lower case; none for a name that is all extension (`.png`), as the gateway reads it. */
function extension(name: string): string {
  const dot = name.lastIndexOf('.')
  return dot > 0 ? name.slice(dot + 1).toLowerCase() : ''
}

export function previewKind(name: string): PreviewKind {
  const ext = extension(name)
  if (IMAGES.has(ext)) return 'image'
  if (MARKDOWN.has(ext)) return 'markdown'
  if (ext === 'json') return 'json'
  return 'text'
}

/**
 * JSON indented when the whole file is here and parses; otherwise as
 * written, with why: `cut-short` (only the start was read) or `invalid`.
 */
export function prettyJson(text: string, truncated: boolean): { text: string; note: null | 'cut-short' | 'invalid' } {
  if (truncated) return { text, note: 'cut-short' }
  try {
    JSON.parse(text)
  } catch {
    return { text, note: 'invalid' }
  }
  return { text: reindent(text), note: null }
}

/**
 * Valid JSON laid out two spaces deep. The text is re-spaced, never
 * re-written, so a number too long for JavaScript keeps all its digits.
 */
function reindent(json: string): string {
  let out = ''
  let depth = 0
  let inString = false
  const line = () => `\n${'  '.repeat(depth)}`
  for (let i = 0; i < json.length; i++) {
    const c = json[i]!
    if (inString) {
      out += c
      if (c === '\\') out += json[++i] ?? ''
      else if (c === '"') inString = false
      continue
    }
    if (c === ' ' || c === '\t' || c === '\n' || c === '\r') continue
    if (c === '"') { inString = true; out += c; continue }
    if (c === '{' || c === '[') {
      const close = c === '{' ? '}' : ']'
      let j = i + 1
      while (/\s/.test(json[j] ?? '')) j++
      if (json[j] === close) { out += c + close; i = j; continue }
      depth++
      out += c + line()
    } else if (c === '}' || c === ']') {
      depth--
      out += line() + c
    } else if (c === ',') out += `,${line()}`
    else if (c === ':') out += ': '
    else out += c
  }
  return out
}
