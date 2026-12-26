import { useState } from 'react'
import { jsonPreview } from '../../core/transcript/audit'
import { ChevronDown, ChevronRight } from '../kit/icons'

const INDENT = 16
// Levels open when the tree is first shown.
const OPEN_DEPTH = 2

const KEY = { color: 'var(--acc-text)' }
const STRING = { color: 'var(--ok)', whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' } as const
const PLAIN = { color: 'var(--warn)' }
const TOGGLE = { display: 'inline-flex', alignItems: 'center', gap: 4, padding: 0, border: 'none', background: 'none', color: 'inherit', font: 'inherit', cursor: 'pointer', textAlign: 'left' } as const

function Scalar({ value }: { value: unknown }) {
  if (typeof value === 'string') return <span style={STRING}>{JSON.stringify(value)}</span>
  return <span style={PLAIN}>{value === undefined ? 'undefined' : JSON.stringify(value)}</span>
}

function Node({ name, value, depth, comma }: { name: string | null; value: unknown; depth: number; comma: boolean }) {
  const many = value !== null && typeof value === 'object' && Object.keys(value).length > 0
  const long = typeof value === 'string' && value.includes('\n')
  const [open, setOpen] = useState(depth < OPEN_DEPTH && !long)
  const label = name === null ? null : <><span style={KEY}>{JSON.stringify(name)}</span>: </>
  const pad = { paddingLeft: depth * INDENT }
  if (!many && !long) {
    return <div style={pad}>{label}<Scalar value={value} />{comma ? ',' : ''}</div>
  }
  const toggle = (
    <button type="button" style={TOGGLE} aria-expanded={open} onClick={() => setOpen((o) => !o)}>
      {open ? <ChevronDown /> : <ChevronRight />}
      <span>{label}{open ? (long ? '' : Array.isArray(value) ? '[' : '{') : <span className="muted">{jsonPreview(value)}</span>}</span>
    </button>
  )
  if (!open) return <div style={pad}>{toggle}{comma ? ',' : ''}</div>
  if (long) return <div style={pad}>{toggle}<Scalar value={value} />{comma ? ',' : ''}</div>
  const entries = Array.isArray(value) ? value.map((v, i) => [String(i), v] as const) : Object.entries(value as object)
  return (
    <div>
      <div style={pad}>{toggle}</div>
      {entries.map(([k, v], i) => (
        <Node key={k} name={Array.isArray(value) ? null : k} value={v} depth={depth + 1} comma={i < entries.length - 1} />
      ))}
      <div style={pad}>{Array.isArray(value) ? ']' : '}'}{comma ? ',' : ''}</div>
    </div>
  )
}

/** JSON as a tree: objects and arrays open and close, a closed one says what it holds. */
export function JsonTree({ value }: { value: unknown }) {
  return <div className="json-tree mono" aria-label="Formatted JSON"><Node name={null} value={value} depth={0} comma={false} /></div>
}
