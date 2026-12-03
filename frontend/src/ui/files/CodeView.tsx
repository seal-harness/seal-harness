import { Fragment, useEffect, useMemo, useState, type CSSProperties } from 'react'
import { inBlocks, readTokens, splitLines, toSpans, type Span } from '../../core/files/highlight'
import { detectLanguage } from '../../core/files/language'
import { highlight } from './highlighter'

/** Lines per block; a long file is drawn in blocks the browser skips while they are out of sight. */
const BLOCK = 200
const LINE_HEIGHT = 20

function Line({ spans }: { spans: Span[] }) {
  return spans.map((s, i) => (s.color || s.className ? <span key={i} className={s.className || undefined} style={s.color ? { color: s.color } : undefined}>{s.text}</span> : s.text))
}

function Lines({ lines, coloured }: { lines: string[]; coloured: Span[][] | null }) {
  if (!coloured) return lines.join('\n')
  return coloured.map((spans, i) => <Fragment key={i}>{i > 0 ? '\n' : null}<Line spans={spans} /></Fragment>)
}

/**
 * A file's text, plain at once, its colours added when the worker has
 * them. Unknown languages, and anything the worker can't do in time, stay plain.
 */
export default function CodeView({ text, path, label, style }: { text: string; path: string; label: string; style: CSSProperties }) {
  const lang = useMemo(() => detectLanguage(path, text), [path, text])
  const lines = useMemo(() => splitLines(text), [text])
  const [coloured, setColoured] = useState<{ text: string; lines: Span[][] } | null>(null)

  useEffect(() => {
    if (!lang) return undefined
    return highlight(lang, text, (data) => {
      const tokens = readTokens(data, lines)
      if (tokens) setColoured({ text, lines: tokens.map(toSpans) })
    })
  }, [lang, text, lines])

  const shown = coloured?.text === text ? coloured.lines : null
  const body = lines.length <= BLOCK
    ? <Lines lines={lines} coloured={shown} />
    : inBlocks(lines, BLOCK).map((block, b) => (
      <span key={b} className="hl-block" style={{ containIntrinsicSize: `auto none auto ${block.length * LINE_HEIGHT}px` }}>
        <Lines lines={block} coloured={shown ? shown.slice(b * BLOCK, b * BLOCK + block.length) : null} />
      </span>
    ))
  return <pre className="mono" style={style} tabIndex={0} aria-label={label} data-language={lang ?? 'text'} data-coloured={shown ? '' : undefined}>{body}</pre>
}
