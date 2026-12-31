import { useEffect, useState } from 'react'
import { formatSize } from '../../core/files/format'
import { createFullPart, createOutputPart, utf8Bytes, type ResultPart, type ShortenedPart } from '../../core/transcript/fullResult'
import { parseReferenceLine } from '../../core/transcript/outputLog'
import { usePorts, useStore } from '../bind/core'

const PRE = { margin: 0, padding: '8px 12px', lineHeight: '20px', background: 'var(--sunken)', overflow: 'auto', maxHeight: 360, whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' } as const
// Each piece is a block of whole lines: a new part then lays out only itself.
const BLOCK = { display: 'block' } as const
const NOTE = { margin: 0, padding: '4px 12px' } as const

/**
 * A shortened part: its preview at once, then the rest as it loads, in
 * parts. Hidden, it stops loading and lets the text go.
 */
function LoadingPart({ sessionId, part, label, initialLoaded }: { sessionId: string; part: ShortenedPart; label: string; initialLoaded?: number }) {
  const ports = usePorts()
  const [full] = useState(() => createFullPart(ports, sessionId, part, initialLoaded))
  useEffect(() => {
    full.open()
    return () => full.close()
  }, [full])
  const now = useStore(full)
  const of = `${formatSize(now.loaded)} of ${formatSize(now.totalBytes)}`
  return (
    <>
      <pre className="mono muted" style={PRE} tabIndex={0} aria-label={label}>
        {now.pieces.map((t, i) => <span key={i} style={BLOCK}>{t}</span>)}
      </pre>
      {now.state === 'loading' ? <p className="t-meta" role="status" style={NOTE}>Loading the rest… {of}</p>
        : now.state === 'failed' ? (
          <p className="t-meta row" role="alert" style={NOTE}>
            Couldn't load the rest ({of} shown).
            <button type="button" className="btn btn-xs" onClick={full.retry}>Try again</button>
          </p>
        ) : now.state === 'done' ? <p className="t-meta" role="status" style={NOTE}>All {formatSize(now.totalBytes)} shown.</p>
        : null}
    </>
  )
}

const isShortened = (p: ResultPart): p is ShortenedPart => p.more !== null

/** The whole tool-output log file, loaded in parts when opened. */
function OutputFile({ sessionId, file, totalBytes, label }: { sessionId: string; file: string; totalBytes: number; label: string }) {
  const ports = usePorts()
  const [full] = useState(() => createOutputPart(ports, sessionId, file, totalBytes))
  useEffect(() => {
    full.open()
    return () => full.close()
  }, [full])
  const now = useStore(full)
  const of = `${formatSize(now.loaded)} of ${formatSize(now.totalBytes)}`
  return (
    <>
      <pre className="mono muted" style={PRE} tabIndex={0} aria-label={label}>
        {now.pieces.map((t, i) => <span key={i} style={BLOCK}>{t}</span>)}
      </pre>
      {now.state === 'loading' ? <p className="t-meta" role="status" style={NOTE}>Loading the log… {of}</p>
        : now.state === 'failed' ? (
          <p className="t-meta row" role="alert" style={NOTE}>
            Couldn't load the log ({of} shown).
            <button type="button" className="btn btn-xs" onClick={full.retry}>Try again</button>
          </p>
        ) : now.state === 'done' ? <p className="t-meta" role="status" style={NOTE}>All {formatSize(now.totalBytes)} shown.</p>
        : null}
    </>
  )
}

/** A result that starts with a tool-output reference line: the line opens the log. */
function OutputLogPart({ sessionId, text, more, label }: { sessionId: string; text: string; more: ShortenedPart['more'] | null; label: string }) {
  const [open, setOpen] = useState(false)
  const parsed = parseReferenceLine(text)
  if (parsed === null) return null
  const nl = text.indexOf('\n')
  const firstLine = nl === -1 ? text : text.slice(0, nl)
  return (
    <div className="col-4" style={{ flexBasis: '100%', minWidth: 0 }}>
      <button type="button" className="btn btn-xs mono" aria-expanded={open} onClick={() => setOpen((v) => !v)}>
        {firstLine}
      </button>
      {more !== null
        ? <LoadingPart sessionId={sessionId} part={{ text: parsed.body, more }} label={label} initialLoaded={utf8Bytes(text)} />
        : parsed.body.length > 0 ? <pre className="mono muted" style={PRE} tabIndex={0} aria-label={label}>{parsed.body}</pre> : null}
      {open ? <OutputFile sessionId={sessionId} file={parsed.file} totalBytes={parsed.bytes} label={`Tool output ${parsed.file}`} /> : null}
    </div>
  )
}

/** A step's whole result as plain text, never rendered as HTML or Markdown. */
export function StepResult({ sessionId, name, parts }: { sessionId: string; name: string; parts: readonly ResultPart[] }) {
  const label = `Result of ${name}`
  if (parts.length === 0) return <p className="t-meta" style={NOTE}>No output</p>
  return (
    <div className="col-4" style={{ flexBasis: '100%', minWidth: 0 }}>
      {parts.map((p, i) => parseReferenceLine(p.text) !== null
        ? <OutputLogPart key={i} sessionId={sessionId} text={p.text} more={isShortened(p) ? p.more : null} label={label} />
        : isShortened(p)
          ? <LoadingPart key={`${p.more.ref.entryId}-${p.more.ref.block}-${p.more.ref.part}`} sessionId={sessionId} part={p} label={label} />
          : <pre key={i} className="mono muted" style={PRE} tabIndex={0} aria-label={label}>{p.text}</pre>)}
    </div>
  )
}
