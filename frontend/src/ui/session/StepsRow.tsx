import { memo, useId, useState } from 'react'
import { durationText, stepsText, type Step, type StepsRow as Row } from '../../core/transcript/steps'
import { Check, ChevronDown, ChevronRight, Cross, IdleDot } from '../kit/icons'
import { RowTools } from './RowTools'
import { StepResult } from './StepResult'

const MARK = { display: 'flex' }
// The row is one box in both states: the summary sits at its top, the steps below it
// in the same border. A button centres its text by default, so the summary says left.
const BOX = { display: 'flex', flexDirection: 'column' } as const
const SUMMARY = { textAlign: 'left' } as const
// An outcome and its count read as one token, tighter than the row's own gap.
const TALLY = { gap: 4 } as const
const TEXT = { minWidth: 0 }
const ROW = { flexWrap: 'wrap' } as const
const INPUT = { margin: 0, padding: '8px 12px', lineHeight: '20px', background: 'var(--sunken)', overflow: 'auto', maxHeight: 360, whiteSpace: 'pre-wrap', overflowWrap: 'anywhere', flexBasis: '100%', minWidth: 0 } as const

function StepMark({ step }: { step: Step }) {
  if (step.failed) return <span className="bad" role="img" aria-label="Failed" style={MARK}><Cross /></span>
  if (step.done) return <span className="ok" role="img" aria-label="Done" style={MARK}><Check /></span>
  return <span className="muted" role="img" aria-label="No result yet" style={MARK}><IdleDot /></span>
}

const toggled = (was: ReadonlySet<string>, key: string) => {
  const next = new Set(was)
  if (!next.delete(key)) next.add(key)
  return next
}

/**
 * The tools used between two messages, closed: how many, how many worked and
 * how many failed (as icons), how long, and what ran ("git ×3 · rg"). Opened,
 * one line per step: its name, a short line of its input and the first line
 * of its result, as text. A step's whole input and whole result show when
 * asked for, and go again when hidden. `target` names a step a link leads to:
 * the row opens with that step's input and result shown.
 */
export const StepsRow = memo(function StepsRow({ row, tabIndex = -1, target = null, open: givenOpen, onToggleOpen, shown: givenShown, onToggleShown, inputs: givenInputs, onToggleInput }: {
  row: Row
  tabIndex?: number
  target?: string | null
  /** Resolved above the row, so the detail level reaches it. */
  open?: boolean
  onToggleOpen?: (next: boolean) => void
  /** Per step: its result is shown. */
  shown?: readonly boolean[]
  onToggleShown?: (stepKey: string, next: boolean) => void
  /** Per step: its input is shown. */
  inputs?: readonly boolean[]
  onToggleInput?: (stepKey: string, next: boolean) => void
}) {
  const [ownOpen, setOpen] = useState(target !== null)
  const none = () => new Set<string>()
  const only = () => (target === null ? none() : new Set([target]))
  const [ownShown, setShown] = useState<ReadonlySet<string>>(only)
  const [ownInputs, setInputs] = useState<ReadonlySet<string>>(only)
  const [was, setWas] = useState(target)
  if (target !== was) {
    setWas(target)
    if (target !== null) {
      setOpen(true)
      setShown((s) => new Set([...s, target]))
      setInputs((s) => new Set([...s, target]))
    }
  }
  const listId = useId()
  // Resolved above wins; otherwise the row's own state, as before (the fork page passes none).
  const open = givenOpen ?? ownOpen
  const toggleOpen = (next: boolean) => (onToggleOpen ? onToggleOpen(next) : setOpen(next))
  const isShown = (i: number, key: string) => givenShown?.[i] ?? ownShown.has(key)
  const isInput = (i: number, key: string) => givenInputs?.[i] ?? ownInputs.has(key)
  const count = stepsText(row.steps.length)
  // Steps with no result yet are neither done nor failed, so they are not counted either way.
  const ok = row.steps.filter((s) => s.done && !s.failed).length
  return (
    <article className={target !== null ? 'msg is-target' : 'msg'} data-scroll-key={row.key} tabIndex={tabIndex} aria-label={row.failed > 0 ? `${count}, ${row.failed} failed` : count}>
      <div className="step" data-steps-box="" style={BOX}>
        <button type="button" className="step-summary step" style={SUMMARY} aria-expanded={open} aria-controls={open ? listId : undefined} onClick={() => { toggleOpen(!open); if (onToggleOpen === undefined) { setShown(none()); setInputs(none()) } }}>
          {open ? <ChevronDown /> : <ChevronRight />}
          <span className="strong nowrap">{count}</span>
          {/* What ran grows into the spare width; the tallies and the duration end the
              row, pushed to the far right so the right edge reads the same on every row. */}
          <span className="muted clip grow">{row.ran}</span>
          {ok > 0 ? <span className="ok row push" role="img" aria-label={`${ok} done`} style={TALLY}><Check />{ok}</span> : null}
          {row.failed > 0 ? <span className="bad row push" role="img" aria-label={`${row.failed} failed`} style={TALLY}><Cross />{row.failed}</span> : null}
          {row.ms !== null ? <span className="muted nowrap push">{durationText(row.ms)}</span> : null}
        </button>
        {open ? (
          <ul id={listId} aria-label="Steps" style={{ listStyle: 'none', margin: 0, padding: 0 }}>
            {row.steps.map((s, si) => (
              <li key={s.key} className={s.key === target ? 'card-row is-target' : 'card-row'} style={ROW}>
                <StepMark step={s} />
                <span className="mono strong nowrap">{s.name}</span>
                <span className="col-4 grow" style={TEXT}>
                  {s.input ? <span className="mono clip" title={s.input}>{s.input}</span> : null}
                  {s.result !== null ? (
                    <span className={`clip ${s.failed ? 'bad' : 'muted'}`} title={s.result}>{s.result || 'No output'}</span>
                  ) : !s.done ? <span className="muted">No result yet</span> : null}
                </span>
                <RowTools anchor={s.anchor} entry={s.entry} title={`Step ${s.name}`} what="step" forkAt={s.forkAt} />
                {s.full ? (
                  <button type="button" className="btn btn-xs" aria-expanded={isInput(si, s.key)} onClick={() => (onToggleInput ? onToggleInput(s.key, !isInput(si, s.key)) : setInputs((was) => toggled(was, s.key)))}>
                    {isInput(si, s.key) ? 'Hide input' : 'Show input'}
                  </button>
                ) : null}
                {s.parts !== null ? (
                  <button type="button" className="btn btn-xs" aria-expanded={isShown(si, s.key)} onClick={() => (onToggleShown ? onToggleShown(s.key, !isShown(si, s.key)) : setShown((was) => toggled(was, s.key)))}>
                    {isShown(si, s.key) ? 'Hide result' : 'Show result'}
                  </button>
                ) : null}
                {s.full && isInput(si, s.key) ? <pre className="mono" tabIndex={0} aria-label={`Input of ${s.name}`} style={INPUT}>{s.full}</pre> : null}
                {s.parts !== null && isShown(si, s.key) ? <StepResult sessionId={row.sessionId} name={s.name} parts={s.parts} /> : null}
              </li>
            ))}
          </ul>
        ) : null}
      </div>
    </article>
  )
})
