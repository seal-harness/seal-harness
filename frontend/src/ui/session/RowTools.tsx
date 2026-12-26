import { createContext, useContext, useState } from 'react'
import type { Route } from '../../core/routes'
import { AppLink } from '../kit/AppLink'
import { Branch, Check } from '../kit/icons'

/** What a row's tools do; given by the transcript. */
export type Audit = {
  /** Copies a link to the row or step named by `anchor`; false when the browser refused. */
  copyLink(anchor: string): Promise<boolean>
  /** Shows the entry exactly as recorded. */
  showRaw(entry: string, title: string): void
}

export const AuditContext = createContext<Audit | null>(null)

/** The fork draft's page at a point (a count of conversation lines); null where Seal cannot fork. */
export const ForkContext = createContext<((at: number) => Route) | null>(null)

const LinkIcon = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}>
    <path d="M6.5 8 a2.5 2.5 0 0 1 0 -3.5 L8 3 a2.5 2.5 0 0 1 3.5 3.5 L10 8" />
    <path d="M9.5 8 a2.5 2.5 0 0 1 0 3.5 L8 13 a2.5 2.5 0 0 1 -3.5 -3.5 L6 8" />
  </svg>
)

const BracesIcon = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}>
    <path d="M6 3 q-2 0 -2 2 v1.5 q0 1.5 -1.5 1.5 q1.5 0 1.5 1.5 V11 q0 2 2 2" />
    <path d="M10 3 q2 0 2 2 v1.5 q0 1.5 1.5 1.5 q-1.5 0 -1.5 1.5 V11 q0 2 -2 2" />
  </svg>
)

// Fits a meta line without making it taller.
const SMALL = { height: 16, padding: '0 4px' }

/** Branch the session from a point: a link to the fork draft there. */
function BranchHere({ at }: { at: number | undefined }) {
  const fork = useContext(ForkContext)
  if (!fork || at === undefined) return null
  return (
    <AppLink to={fork(at)} className="btn btn-xs btn-quiet" style={SMALL} aria-label="Branch session from here" title="Branch session from here">
      <Branch />
    </AppLink>
  )
}

/**
 * A row's own tools: copy a link to it, show its entry as recorded, and,
 * with `forkAt`, branch the session from it. `what` names the row for
 * assistive technology ("message", "step").
 */
export function RowTools({ anchor, entry, title, what = 'message', forkAt }: { anchor: string; entry: string | null; title: string; what?: string; forkAt?: number }) {
  const audit = useContext(AuditContext)
  const [copied, setCopied] = useState<boolean | null>(null)
  if (!audit) return <BranchHere at={forkAt} />
  const copy = async () => setCopied(await audit.copyLink(anchor))
  return (
    <span className="row-tools">
      <button type="button" className="btn btn-xs btn-quiet" style={SMALL} aria-label={`Copy link to this ${what}`} title={copied === false ? "Couldn't copy: the browser refused" : 'Copy link'} onClick={() => void copy()}>
        {copied ? <Check /> : <LinkIcon />}
        {copied ? <span role="status">Link copied</span> : copied === false ? <span role="status">Couldn&apos;t copy</span> : null}
      </button>
      {entry !== null ? (
        <button type="button" className="btn btn-xs btn-quiet" style={SMALL} aria-label={`Show the recorded JSON of this ${what}`} title="Recorded JSON" onClick={() => audit.showRaw(entry, title)}>
          <BracesIcon />
        </button>
      ) : null}
      <BranchHere at={forkAt} />
    </span>
  )
}
