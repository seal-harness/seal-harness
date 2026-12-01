import { memo, useId, useState } from 'react'
import { durationText, stepsText, type Step, type StepsRow as Row } from '../../core/transcript/steps'
import { Check, ChevronDown, ChevronRight, Cross, IdleDot } from '../kit/icons'
import { StepResult } from './StepResult'

const MARK = { display: 'flex' }
const TEXT = { minWidth: 0 }
const ROW = { flexWrap: 'wrap' } as const

function StepMark({ step }: { step: Step }) {
  if (step.failed) return <span className="bad" role="img" aria-label="Failed" style={MARK}><Cross /></span>
  if (step.done) return <span className="ok" role="img" aria-label="Done" style={MARK}><Check /></span>
  return <span className="muted" role="img" aria-label="No result yet" style={MARK}><IdleDot /></span>
}

/**
 * The tools used between two messages, closed: how many, how many failed,
 * how long. Opened, one line per step: its name, a short line of its input
 * and the first line of its result, as text. A step's whole result shows
 * when asked for, and goes again when hidden.
 */
export const StepsRow = memo(function StepsRow({ row, tabIndex = -1 }: { row: Row; tabIndex?: number }) {
  const [open, setOpen] = useState(false)
  const [shown, setShown] = useState<ReadonlySet<string>>(() => new Set())
  const toggle = (key: string) => setShown((was) => {
    const next = new Set(was)
    if (!next.delete(key)) next.add(key)
    return next
  })
  const listId = useId()
  const count = stepsText(row.steps.length)
  return (
    <article className="msg" data-scroll-key={row.key} tabIndex={tabIndex} aria-label={row.failed > 0 ? `${count}, ${row.failed} failed` : count}>
      <button type="button" className="step" aria-expanded={open} aria-controls={open ? listId : undefined} onClick={() => { setOpen((o) => !o); setShown(new Set()) }}>
        {open ? <ChevronDown /> : <ChevronRight />}
        <span className="strong">{count}</span>
        {row.failed > 0 ? <span className="bad strong">{row.failed} failed</span> : null}
        {row.ms !== null ? <span className="muted">{durationText(row.ms)}</span> : null}
      </button>
      {open ? (
        <ul id={listId} className="card" aria-label="Steps" style={{ listStyle: 'none', margin: 0, padding: 0 }}>
          {row.steps.map((s) => (
            <li key={s.key} className="card-row" style={ROW}>
              <StepMark step={s} />
              <span className="mono strong nowrap">{s.name}</span>
              <span className="col-4 grow" style={TEXT}>
                {s.input ? <span className="mono clip" title={s.input}>{s.input}</span> : null}
                {s.result !== null ? (
                  <span className={`clip ${s.failed ? 'bad' : 'muted'}`} title={s.result}>{s.result || 'No output'}</span>
                ) : !s.done ? <span className="muted">No result yet</span> : null}
              </span>
              {s.parts !== null ? (
                <button type="button" className="btn btn-xs" aria-expanded={shown.has(s.key)} onClick={() => toggle(s.key)}>
                  {shown.has(s.key) ? 'Hide result' : 'Show result'}
                </button>
              ) : null}
              {s.parts !== null && shown.has(s.key) ? <StepResult sessionId={row.sessionId} name={s.name} parts={s.parts} /> : null}
            </li>
          ))}
        </ul>
      ) : null}
    </article>
  )
})
