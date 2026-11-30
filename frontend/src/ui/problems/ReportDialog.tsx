import { useEffect, useId, useRef, useState } from 'react'
import { getVersion, type BuildInfo, type ProblemItem } from '../../core/api/problems'
import { problemReport } from '../../core/problems/report'
import { usePorts } from '../bind/core'
import { copyText } from '../platform/clipboard'
import { Check } from './icons'

type Copy = 'idle' | 'copied' | 'refused'

/**
 * The report preview. It shows exactly the text Copy writes, says what is
 * left out, and when the browser refuses the clipboard it shows the text
 * selected so it can be copied by hand.
 */
export function ReportDialog({ item, onClose }: { item: ProblemItem; onClose: () => void }) {
  const ports = usePorts()
  const id = useId()
  const [build, setBuild] = useState<BuildInfo | null | undefined>(undefined)
  const [copy, setCopy] = useState<Copy>('idle')
  const manual = useRef<HTMLTextAreaElement>(null)
  useEffect(() => {
    let gone = false
    void getVersion(ports).then((r) => { if (!gone) setBuild(r.ok ? r.value : null) })
    return () => { gone = true }
  }, [ports])
  useEffect(() => { if (copy === 'refused') manual.current?.select() }, [copy])
  const report = build === undefined ? null : problemReport(item, build)
  const doCopy = async () => {
    if (!report) return
    setCopy((await copyText(report.text)) ? 'copied' : 'refused')
  }
  return (
    <div className="scrim" style={{ position: 'fixed', zIndex: 10 }}>
      <div
        className="dialog"
        role="dialog"
        aria-modal="true"
        aria-labelledby={`${id}-title`}
        style={{ width: 640, maxWidth: '100%' }}
        onKeyDown={(e) => { if (e.key === 'Escape') onClose() }}
      >
        <div className="dialog-body">
          <h2 className="t-head" id={`${id}-title`}>Report for the maintainers</h2>
          <p className="t-meta">This is exactly what will be copied.</p>
          <div className="card card-pad">
            {report ? (
              <div className="kv mono" style={{ gridTemplateColumns: '120px 1fr' }} aria-label="Report">
                {report.rows.map(([k, v]) => [<span key={`${k}-k`}>{k}</span>, <span key={`${k}-v`}>{v}</span>])}
              </div>
            ) : (
              <span className="result is-working" role="status"><span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Loading…</span>
            )}
          </div>
          {report && <p className="muted">{report.leftOut}</p>}
          {report && copy === 'refused' && (
            <div className="col-4">
              <span className="t-meta bad" role="status">The browser didn't allow copying. The text is selected: press Ctrl C.</span>
              <textarea ref={manual} className="input mono" readOnly rows={report.rows.length} value={report.text} aria-label="Report text" />
            </div>
          )}
        </div>
        <div className="dialog-actions">
          {copy === 'copied' && <span className="result" role="status" style={{ marginRight: 'auto' }}><Check />Copied</span>}
          <button type="button" className="btn" onClick={onClose}>{copy === 'idle' ? 'Cancel' : 'Close'}</button>
          <button type="button" className="btn btn-primary" autoFocus disabled={!report} onClick={() => void doCopy()}>
            {copy === 'copied' ? 'Copy again' : 'Copy report'}
          </button>
        </div>
      </div>
    </div>
  )
}
