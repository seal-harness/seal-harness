import { useEffect, useId, useMemo, useRef, useState } from 'react'
import type { Artifact, CaptureFacts } from '../../core/bugreport/facts'
import { artifactText } from '../../core/bugreport/facts'
import { bugReport, type BuildInfo } from '../../core/bugreport/report'
import { formatSize } from '../../core/files/format'
import { copyText } from '../platform/clipboard'
import { Check } from '../health/icons'

const ISSUE_URL = 'https://github.com/seal-harness/seal-harness/issues/new?template=bug_report.yml'

export type ReportDialogProps = {
  facts: CaptureFacts
  /** null when the capture produced nothing: the empty state. */
  artifact: Artifact | null
  /** undefined while the version read is in flight; null when it failed. */
  build: BuildInfo | null | undefined
  /** Save the artifact; the name, or null when the writer threw. */
  onSave: () => string | null
  onDiscard: () => void
  /** Close after the work is kept: the same state change as Discard. */
  onClose: () => void
}

/**
 * The one dialog either capture opens: the artifact, the metadata the app
 * filled in by itself, a "what went wrong" box, and the three actions.
 *
 * The rows SHOWN are exactly the rows the copied text contains: one `bugReport()`
 * result feeds both, and the first Copy freezes them — a `Seal version` row that
 * settles afterwards appears only on "Copy again". The text box is re-read on
 * every Copy.
 */
export function ReportDialog({ facts, artifact, build, onSave, onDiscard, onClose }: ReportDialogProps) {
  const id = useId()
  const empty = artifact === null
  const [what, setWhat] = useState('')
  const [snap, setSnap] = useState<{ rows: [string, string][]; text: string } | null>(null)
  const [copied, setCopied] = useState(false)
  const [refused, setRefused] = useState(false)
  const [saved, setSaved] = useState(false)
  const [saveFailed, setSaveFailed] = useState(false)
  const copyRef = useRef<HTMLButtonElement>(null)
  const discardRef = useRef<HTMLButtonElement>(null)
  const manual = useRef<HTMLTextAreaElement>(null)

  const report = bugReport(facts, artifact, build ?? null, what)
  const rows = snap ? snap.rows : report.rows

  const url = useMemo(() => (artifact ? URL.createObjectURL(artifact.bytes) : null), [artifact])
  useEffect(() => () => { if (url) URL.revokeObjectURL(url) }, [url])

  useEffect(() => {
    // Copy is the outcome that keeps the work; with nothing captured, Discard is
    // the only control left to take the focus.
    ;(empty ? discardRef.current : copyRef.current)?.focus()
    // eslint-disable-next-line react-hooks/exhaustive-deps -- opens once
  }, [])

  useEffect(() => { if (refused) manual.current?.select() }, [refused])

  const doCopy = async () => {
    const r = bugReport(facts, artifact, build ?? null, what)
    setSnap({ rows: r.rows, text: r.text })
    const ok = await copyText(r.text)
    setCopied(ok)
    setRefused(!ok)
  }

  const doSave = () => {
    const name = onSave()
    setSaveFailed(name === null)
    setSaved(name !== null)
  }

  const factsLine = artifact
    ? `${artifactText(artifact)} · ${formatSize(artifact.bytes.size)}`
    : 'Nothing was captured.'

  const left = copied || saved
  return (
    <div className="scrim" style={{ position: 'fixed', zIndex: 10 }}>
      <div
        className="dialog bug-report"
        role="dialog"
        aria-modal="true"
        aria-labelledby={`${id}-title`}
        onKeyDown={(e) => { if (e.key === 'Escape') { e.preventDefault(); onDiscard() } }}
      >
        <div className="dialog-body">
          <h2 className="t-head" id={`${id}-title`}>Bug report</h2>
          {artifact && url ? (
            artifact.kind === 'image'
              ? <img className="bug-artifact" src={url} alt={`Bug report screenshot, ${factSize(artifact)}`} />
              : (
                <video className="bug-artifact" src={url} controls aria-label="The recording">
                  <track kind="captions" label="No audio" />
                </video>
              )
          ) : null}
          <p className="t-meta">{factsLine}</p>
          <div className="card card-pad">
            <div className="kv mono" style={{ gridTemplateColumns: '120px 1fr' }} aria-label="Report">
              {rows.map(([k, v]) => [<span key={`${k}-k`}>{k}</span>, <span key={`${k}-v`}>{v}</span>])}
            </div>
          </div>
          <div className="field">
            <label htmlFor={`${id}-what`}>What went wrong</label>
            <textarea id={`${id}-what`} className="textarea" rows={3} value={what}
              onChange={(e) => setWhat(e.target.value)} placeholder="What did you expect, and what happened instead?" />
          </div>
          <p className="muted">{report.leftOut}</p>
          {artifact ? <p className="t-meta">{report.dialogNote}</p> : null}
          {refused ? (
            <div className="col-4">
              <span className="t-meta bad" role="status">The browser didn&apos;t allow copying. The text is selected: press Ctrl C.</span>
              <textarea ref={manual} className="input mono" readOnly rows={snap?.rows.length ?? rows.length} value={snap?.text ?? report.text} aria-label="Report text" />
            </div>
          ) : null}
          <p className="t-meta">
            <a href={ISSUE_URL} target="_blank" rel="noreferrer">Open the bug report form on GitHub</a>
          </p>
        </div>
        <div className="dialog-actions">
          {copied && <span className="result" role="status" style={{ marginRight: 'auto' }}><Check />Copied</span>}
          {saved && <span className="result" role="status" style={{ marginRight: 'auto' }}>Saved to Downloads</span>}
          {saveFailed && <span className="t-meta bad" role="status" style={{ marginRight: 'auto' }}>The file could not be saved.</span>}
          {left
            ? <button type="button" className="btn" onClick={onClose}>Close</button>
            : <button ref={discardRef} type="button" className="btn btn-danger" onClick={onDiscard}>Discard</button>}
          {artifact ? <button type="button" className="btn btn-primary" onClick={doSave}>Save</button> : null}
          {artifact ? (
            <button ref={copyRef} type="button" className="btn btn-primary" onClick={() => void doCopy()}>
              {copied ? 'Copy again' : 'Copy report'}
            </button>
          ) : null}
        </div>
      </div>
    </div>
  )
}

function factSize(a: Artifact): string {
  return a.kind === 'image' ? `${a.width} × ${a.height}` : `${Math.round(a.ms / 1000)}s`
}
