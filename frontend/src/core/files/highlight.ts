/**
 * Colours for a file's text: the theme the highlighter is given, and the
 * checks its answer passes before any of it reaches the page. Every colour
 * is one of our `--hl-` variables (defined in app.css for both themes), so
 * nothing the highlighter returns can carry its own style.
 */

/** One piece of a line, as the highlighter gives it. `fontStyle` is a bit set: 1 italic, 2 bold, 4 underline, 8 struck through. */
export type Token = { content: string; color?: string; fontStyle?: number }

/** What a token is drawn as: its text, a checked colour (none for the usual one), and its style classes. */
export type Span = { text: string; color: string | null; className: string }

const v = (name: string) => `var(--hl-${name})`
const DEFAULT_COLOR = v('foreground')

const rule = (scope: string[], foreground?: string, fontStyle?: string) => ({ scope, settings: { foreground, fontStyle } })

/** A TextMate theme whose colours are our variables. */
export const HIGHLIGHT_THEME = {
  name: 'seal',
  type: 'light' as const,
  colors: { 'editor.foreground': DEFAULT_COLOR, 'editor.background': v('background') },
  tokenColors: [
    rule(['comment', 'punctuation.definition.comment', 'string.comment'], v('token-comment'), 'italic'),
    rule(['string', 'markup.inline.raw', 'markup.fenced_code', 'markup.raw'], v('token-string')),
    rule(['constant', 'support.constant', 'variable.other.constant', 'variable.other.enummember', 'entity.name.constant'], v('token-constant')),
    rule(['keyword', 'storage', 'storage.type', 'storage.modifier', 'keyword.control', 'variable.language'], v('token-keyword')),
    rule(['keyword.operator', 'punctuation', 'meta.brace'], v('token-punctuation')),
    rule(['entity.name.function', 'support.function', 'meta.function-call.generic'], v('token-function')),
    rule(['entity.name.type', 'entity.name.class', 'entity.name.namespace', 'support.type', 'support.class', 'entity.other.inherited-class', 'entity.name.tag', 'entity.name.section'], v('token-type')),
    rule(['variable.parameter', 'entity.other.attribute-name', 'support.type.property-name', 'meta.object-literal.key'], v('token-parameter')),
    rule(['punctuation.definition.template-expression', 'punctuation.section.embedded', 'constant.character.escape', 'string.regexp'], v('token-string-expression')),
    rule(['markup.inserted', 'punctuation.definition.inserted'], v('token-inserted')),
    rule(['markup.deleted', 'punctuation.definition.deleted'], v('token-deleted')),
    rule(['markup.changed', 'meta.diff.range', 'meta.diff.header'], v('token-function')),
    rule(['markup.heading', 'markup.heading entity.name'], v('token-keyword'), 'bold'),
    rule(['markup.bold'], undefined, 'bold'),
    rule(['markup.italic'], undefined, 'italic'),
    rule(['markup.underline.link', 'string.other.link', 'meta.link'], v('token-link'), 'underline'),
  ],
}

const COLOR = /^var\(--hl-[a-z-]+\)$/

/** The colour, if it is exactly one of our variables; otherwise none. */
export function safeColor(color: unknown): string | null {
  return typeof color === 'string' && COLOR.test(color) ? color : null
}

function styleClass(fontStyle = 0): string {
  return [fontStyle & 1 ? 'hl-i' : '', fontStyle & 2 ? 'hl-b' : '', fontStyle & 4 ? 'hl-u' : '', fontStyle & 8 ? 'hl-s' : ''].filter(Boolean).join(' ')
}

/** A line's tokens as spans to draw, neighbours that look the same joined. */
export function toSpans(line: Token[]): Span[] {
  const spans: Span[] = []
  for (const token of line) {
    const checked = safeColor(token.color)
    const color = checked === DEFAULT_COLOR ? null : checked
    const className = styleClass(token.fontStyle)
    const last = spans[spans.length - 1]
    if (last && last.color === color && last.className === className) last.text += token.content
    else spans.push({ text: token.content, color, className })
  }
  return spans
}

function isToken(t: unknown): t is Token {
  if (typeof t !== 'object' || t === null) return false
  const { content, color, fontStyle } = t as Record<string, unknown>
  return typeof content === 'string' && (color === undefined || typeof color === 'string') && (fontStyle === undefined || typeof fontStyle === 'number')
}

/**
 * The highlighter's answer, if it is well formed and its text is exactly
 * the lines shown: the colours may only dress the text, never change it.
 */
export function readTokens(data: unknown, lines: string[]): Token[][] | null {
  if (!Array.isArray(data) || data.length !== lines.length) return null
  for (const [i, line] of data.entries()) {
    if (!Array.isArray(line) || !line.every(isToken)) return null
    if (line.map((t) => t.content).join('') !== lines[i]) return null
  }
  return data as Token[][]
}

/** A text's lines, as the highlighter splits them. */
export function splitLines(text: string): string[] {
  return text.split(/\r?\n/)
}

/** A list cut into runs of `size`, the last one shorter. */
export function inBlocks<T>(items: T[], size: number): T[][] {
  const blocks: T[][] = []
  for (let i = 0; i < items.length; i += size) blocks.push(items.slice(i, i + size))
  return blocks
}
