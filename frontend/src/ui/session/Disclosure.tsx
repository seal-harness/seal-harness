import { useId, useState, type ReactNode } from 'react'
import { ChevronDown, ChevronRight } from '../kit/icons'

/**
 * A labelled part that opens and closes.
 *
 * Three ways to use it, and the difference matters:
 *
 * - `onToggle` given: **fully controlled**. It keeps no state of its own and renders
 *   exactly the `open` it is given, so a decision made above it (the detail level, a
 *   link, a turn's own control) reaches it. Clicking only asks.
 * - `open` only: the old latch, reacting on **both** edges, so an outside `false`
 *   closes it as well as an outside `true` opening it. No product path uses this any
 *   more — every call site is controlled — but the component's contract is not
 *   narrowed, so it is kept and tested directly.
 * - neither: internal state, as it always was.
 */
export function Disclosure({ label, summary, open: opened, onToggle, children }: {
  label: string
  summary?: string
  open?: boolean
  onToggle?: (next: boolean) => void
  children: ReactNode
}) {
  const controlled = onToggle !== undefined
  const [own, setOwn] = useState(opened ?? false)
  const [was, setWas] = useState(opened ?? false)
  // The latch form follows its flag on both edges. Doing this during render (rather than in
  // an effect) keeps the first paint correct.
  if (!controlled && opened !== undefined && opened !== was) {
    setWas(opened)
    setOwn(opened)
  }
  const open = controlled ? (opened ?? false) : own
  const id = useId()
  return (
    <>
      <button
        type="button"
        className="step"
        aria-expanded={open}
        aria-controls={open ? id : undefined}
        onClick={() => (controlled ? onToggle(!open) : setOwn((o) => !o))}
      >
        {open ? <ChevronDown /> : <ChevronRight />}
        <span className="strong nowrap">{label}</span>
        {summary ? <span className="muted clip">{summary}</span> : null}
      </button>
      {open ? <div id={id}>{children}</div> : null}
    </>
  )
}
