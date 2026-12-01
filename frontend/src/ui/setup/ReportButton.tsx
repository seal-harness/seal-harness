import { useState } from 'react'
import { setupReport, type SetupFacts } from '../../core/setup/report'
import { ReportDialog } from '../problems/ReportDialog'

/** Copy report on a setup failure card: the dialog shows exactly what is copied first. */
export function ReportButton({ facts }: { facts: SetupFacts }) {
  const [open, setOpen] = useState(false)
  return (
    <>
      <button type="button" className="btn btn-sm" onClick={() => setOpen(true)}>Copy report</button>
      {open ? <ReportDialog make={(build) => setupReport(facts, build)} onClose={() => setOpen(false)} /> : null}
    </>
  )
}
