import { useEffect, useState } from 'react'
import { formatSize } from '../../core/files/format'
import { createFullPart, type ResultPart, type ShortenedPart } from '../../core/transcript/fullResult'
import { usePorts, useStore } from '../bind/core'

const PRE = { margin: 0, padding: '8px 12px', lineHeight: '20px', background: 'var(--sunken)', overflow: 'auto', maxHeight: 360, whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' } as const
// Each piece is a block of whole lines: a new part then lays out only itself.
const BLOCK = { display: 'block' } as const
const NOTE = { margin: 0, padding: '4px 12px' } as const

/**
 * A shortened part: its preview at once, then the rest as it loads, in
 * parts. Hidden, it stops loading and lets the text go.
 */
function LoadingPart({ sessionId, part, label }: { sessionId: string; part: ShortenedPart; label: string }) {
  const ports = usePorts()
  const [full] = useState(() => createFullPart(ports, sessionId, part))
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

/** A step's whole result as plain text, never rendered as HTML or Markdown. */
export function StepResult({ sessionId, name, parts }: { sessionId: string; name: string; parts: readonly ResultPart[] }) {
  const label = `Result of ${name}`
  if (parts.length === 0) return <p className="t-meta" style={NOTE}>No output</p>
  return (
    <div className="col-4" style={{ flexBasis: '100%', minWidth: 0 }}>
      {parts.map((p, i) => isShortened(p)
        ? <LoadingPart key={`${p.more.ref.entryId}-${p.more.ref.block}-${p.more.ref.part}`} sessionId={sessionId} part={p} label={label} />
        : <pre key={i} className="mono muted" style={PRE} tabIndex={0} aria-label={label}>{p.text}</pre>)}
    </div>
  )
}
