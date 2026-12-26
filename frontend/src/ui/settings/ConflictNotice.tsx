import { useState } from 'react'
import { ConfirmDialog } from './ConfirmDialog'

const WARN_BIG = (
  <svg width="16" height="16" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 1.5 L15 14 H1 Z" /></svg>
)

/** One field, as typed here and as Seal has it saved. */
export type CompareRow = { label: string; mine: string; saved: string }

const TEXT = { whiteSpace: 'pre-wrap', overflowWrap: 'anywhere', margin: 0 } as const

/** The fields that differ, yours beside the saved one. */
function Comparison({ rows }: { rows: CompareRow[] }) {
  const differ = rows.filter((r) => r.mine !== r.saved)
  if (differ.length === 0) return <p className="muted">The fields on this page are the same in both. The saved one changed in a way this page doesn't show.</p>
  return (
    <div className="col-12" aria-label="Your edits and the saved version" role="group">
      {differ.map((r) => (
        <div key={r.label} className="col-4">
          <span className="strong">{r.label}</span>
          <div className="row-12" style={{ alignItems: 'flex-start' }}>
            <div className="col-4 grow" style={{ flexBasis: 0, minWidth: 0 }}><span className="t-meta">Yours</span><pre className="mono" style={TEXT}>{r.mine || '(empty)'}</pre></div>
            <div className="col-4 grow" style={{ flexBasis: 0, minWidth: 0 }}><span className="t-meta">Saved</span><pre className="mono" style={TEXT}>{r.saved || '(empty)'}</pre></div>
          </div>
        </div>
      ))}
    </div>
  )
}

/**
 * The item being edited was changed elsewhere after the edit started, so
 * saving it would overwrite that change. Nothing is overwritten and the
 * typed text stays until the person chooses: keep mine, load the saved
 * one (after a confirm), or compare the two first.
 */
export function ConflictNotice({ what, rows, onKeepMine, onLoadSaved }: {
  what: string
  rows: CompareRow[]
  onKeepMine: () => void
  onLoadSaved: () => void
}) {
  const [comparing, setComparing] = useState(false)
  const [confirming, setConfirming] = useState(false)
  return (
    <div className="editor-result">
      <div className="notice" role="alert" style={{ maxWidth: 640 }}>
        <span className="warn" style={{ display: 'flex', padding: '4px 0' }} role="img" aria-label="Needs a decision">{WARN_BIG}</span>
        <div className="col-12 grow">
          <div className="col-4">
            <span className="t-head">This {what} was changed elsewhere while you were editing</span>
            <p>Nothing was overwritten. Your edits are in the form above, and the saved version is kept by Seal. Choose which one to go on with.</p>
          </div>
          <div className="row-12" style={{ alignItems: 'flex-start' }}>
            <div className="col-4 grow"><button type="button" className="btn" onClick={onKeepMine}>Keep mine</button><span className="t-meta">Saving then replaces the saved version.</span></div>
            <div className="col-4 grow"><button type="button" className="btn" onClick={() => setConfirming(true)}>Load the saved one</button><span className="t-meta">Your edits here are dropped.</span></div>
            <div className="col-4 grow"><button type="button" className="btn" aria-expanded={comparing} onClick={() => setComparing(!comparing)}>Compare</button><span className="t-meta">Shows both, field by field.</span></div>
          </div>
          {comparing ? <Comparison rows={rows} /> : null}
        </div>
      </div>
      {confirming ? (
        <ConfirmDialog
          title={<>Load the saved {what}?</>}
          confirm="Load the saved one"
          onConfirm={() => { setConfirming(false); onLoadSaved() }}
          onCancel={() => setConfirming(false)}
        >
          <p className="muted">Your edits to this {what} are dropped. This cannot be undone.</p>
        </ConfirmDialog>
      ) : null}
    </div>
  )
}
