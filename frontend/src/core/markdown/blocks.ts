/**
 * Splits a reply into chunks of Markdown that can be parsed on their own, so
 * a reply that is still streaming in re-parses only its last chunk.
 *
 * A chunk ends at a blank line where the parser starts afresh: outside a code
 * fence, and not before a line that would carry on the previous block (an
 * indented line, another item of an open list, or a quote line after a
 * single blank line that follows a quote line).
 * Joining two chunks by mistake costs nothing but speed, so every doubtful
 * case joins.
 *
 * Once the line after a boundary has shown enough to decide it, the chunk
 * before is finished: appending text never changes it, and the splitter
 * hands back the very same object with the same id. React can then skip it
 * by identity, and only the last chunk draws again.
 */

import { type MdBlock, parseMarkdown } from './parse'

export interface MdChunk {
  /** Stable for as long as the chunk keeps its place in the reply. */
  readonly id: string
  /** The chunk's text, without the blank lines around it. */
  readonly source: string
  readonly blocks: readonly MdBlock[]
}

export interface BlockSplitter {
  /** Chunks for `text`; unchanged chunks are the objects returned last time. */
  split(text: string): readonly MdChunk[]
}

const FENCE_RE = /^\s{0,3}(`{3,}|~{3,})/
const LIST_RE = /^\s*(?:[-*+]|\d{1,9}[.)])\s/
const QUOTE_RE = /^\s{0,3}>/
/** An unfinished last line that could still turn into a list item. */
const MAYBE_LIST_RE = /^(?:[-*+]|\d{1,9}[.)]?)$/

interface Span {
  start: number
  end: number
  /** A list started in this chunk; once open, only a split closes it. */
  inList: boolean
  lastLine: string
}

/** Chunks of `text` from `from`, which must be a chunk boundary. All but the
 *  last are finished. */
function scan(text: string, from: number): Span[] {
  const spans: Span[] = []
  let current: Span | null = null
  let blanks = 0
  let fence: string | null = null
  let lineStart = from
  while (lineStart < text.length) {
    const newline = text.indexOf('\n', lineStart)
    const complete = newline !== -1
    const lineEnd = complete ? newline : text.length
    const line = text.slice(lineStart, lineEnd)
    const next = lineEnd + 1

    if (fence !== null && current !== null) {
      current.end = lineEnd
      const trimmed = line.trim()
      if (complete && trimmed.length >= 3 && trimmed === fence.repeat(trimmed.length)) fence = null
    } else if (line.trim() === '') {
      if (current !== null) blanks++
    } else {
      if (current === null) {
        current = fresh(lineStart)
      } else if (blanks > 0 && startsAfresh(current, line, blanks, complete)) {
        spans.push(current)
        current = fresh(lineStart)
      }
      current.end = lineEnd
      current.lastLine = line
      if (LIST_RE.test(line)) current.inList = true
      blanks = 0
      // Every fence-like line opens a fence here. The parser instead folds a
      // fence line directly under a list item into the item's text, so in
      // that one case the chunks can be drawn differently from a whole parse.
      const opened = complete ? FENCE_RE.exec(line) : null
      if (opened !== null) fence = opened[1]![0]!
    }
    lineStart = next
  }
  if (current === null) return spans
  // An open fence keeps everything to the end, trailing newlines included.
  if (fence !== null) current.end = text.length
  spans.push(current)
  return spans
}

function fresh(start: number): Span {
  return { start, end: start, inList: false, lastLine: '' }
}

/** True when the parser, after `blanks` blank lines, starts a new block at
 *  `line`, and nothing appended can change that. */
function startsAfresh(before: Span, line: string, blanks: number, complete: boolean): boolean {
  if (/^\s/.test(line)) return false
  if (blanks === 1 && line.startsWith('>') && QUOTE_RE.test(before.lastLine)) return false
  if (before.inList && (LIST_RE.test(line) || (!complete && MAYBE_LIST_RE.test(line)))) return false
  return true
}

export function createBlockSplitter(): BlockSplitter {
  let lastText = ''
  let last: readonly MdChunk[] = []
  let lastStarts: number[] = []

  return {
    split(text) {
      if (text === lastText && last.length > 0) return last
      // When the text only grew, finished chunks and their places stay.
      const kept = text.startsWith(lastText) ? Math.max(last.length - 1, 0) : 0
      const from = kept < lastStarts.length ? lastStarts[kept]! : 0
      const spans = scan(text, from)
      const chunks: MdChunk[] = last.slice(0, kept)
      const starts = lastStarts.slice(0, kept)
      for (const span of spans) {
        const index = chunks.length
        const source = text.slice(span.start, span.end)
        const previous = last[index]
        chunks.push(
          previous !== undefined && previous.source === source
            ? previous
            : { id: `b${index}`, source, blocks: parseMarkdown(source) },
        )
        starts.push(span.start)
      }
      lastText = text
      last = chunks
      lastStarts = starts
      return chunks
    },
  }
}
