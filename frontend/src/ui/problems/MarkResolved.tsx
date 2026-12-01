import { useState } from 'react'
import { createResolve } from '../../core/problems/resolve'
import { usePorts, useStore } from '../bind/core'
import { Check, Cross } from '../health/icons'

const SPIN = { width: 12, height: 12 }

/**
 * Mark resolved for one problem. While Seal works the button says so; a
 * refusal shows Seal's reason beside the button and the problem stays; with
 * no answer it says so and offers to check the list again. When Seal
 * confirms, the list reloads and the problem moves to Resolved.
 */
export function MarkResolved({ problemId, onDone, onCheck }: { problemId: string; onDone: () => void; onCheck: () => void }) {
  const ports = usePorts()
  const [action] = useState(() => createResolve(ports, problemId))
  const s = useStore(action)
  const start = () => void action.start().then((r) => { if (r.phase === 'done') onDone() })
  if (s.phase === 'done') return <span className="result" role="status"><Check />Marked resolved</span>
  if (s.phase === 'pending') {
    return (
      <button type="button" className="btn btn-sm" disabled aria-busy="true">
        <span className="spin" aria-hidden="true" style={SPIN} />Marking as resolved…
      </button>
    )
  }
  return (
    <>
      <button type="button" className="btn btn-sm" onClick={start}>Mark resolved</button>
      {s.phase === 'unknown' && (
        <span className="row" role="status">
          <span className="warn">We couldn't confirm this.</span>
          <button type="button" className="btn btn-sm" onClick={() => { action.reset(); onCheck() }}>Check again</button>
        </span>
      )}
      {(s.phase === 'refused' || s.phase === 'failed') && (
        <span className="bad row" role="status"><Cross />{s.error.message}</span>
      )}
    </>
  )
}
