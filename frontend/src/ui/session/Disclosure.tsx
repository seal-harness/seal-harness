import { useId, useState, type ReactNode } from 'react'
import { ChevronDown, ChevronRight } from '../kit/icons'

/** A labelled part that stays closed until asked for; `open` opens it from outside (a link leads to it). */
export function Disclosure({ label, summary, open: opened = false, children }: { label: string; summary?: string; open?: boolean; children: ReactNode }) {
  const [open, setOpen] = useState(opened)
  const [was, setWas] = useState(opened)
  if (opened !== was) {
    setWas(opened)
    if (opened) setOpen(true)
  }
  const id = useId()
  return (
    <>
      <button type="button" className="step" aria-expanded={open} aria-controls={open ? id : undefined} onClick={() => setOpen((o) => !o)}>
        {open ? <ChevronDown /> : <ChevronRight />}
        <span className="strong nowrap">{label}</span>
        {summary ? <span className="muted clip">{summary}</span> : null}
      </button>
      {open ? <div id={id}>{children}</div> : null}
    </>
  )
}
