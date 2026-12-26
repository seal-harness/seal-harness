import { useEffect, useRef, useState, type KeyboardEvent } from 'react'
import { ALL_ROW_FIELDS, moveField, ROW_FIELD_LABELS, toggleField, type RowField } from '../../core/sessions/rowFields'

const Gear = () => (
  <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}>
    <path d="M8 5.5 a2.5 2.5 0 1 0 0 5 a2.5 2.5 0 1 0 0 -5" />
    <path d="M8 1.5 v1.5 M8 13 v1.5 M3.2 3.2 l1.1 1.1 M11.7 11.7 l1.1 1.1 M1.5 8 h1.5 M13 8 h1.5 M3.2 12.8 l1.1 -1.1 M11.7 4.3 l1.1 -1.1" />
  </svg>
)
const Up = () => <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M3 10 L8 5 L13 10" /></svg>
const Down = () => <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M3 6 L8 11 L13 6" /></svg>

/**
 * Chooses what the second line of each session row shows, and in which
 * order. Opens above its button; Esc or a click elsewhere closes it.
 */
export function RowFieldsChooser({ fields, onChange }: { fields: readonly RowField[]; onChange: (fields: RowField[]) => void }) {
  const [open, setOpen] = useState(false)
  const box = useRef<HTMLDivElement>(null)
  const button = useRef<HTMLButtonElement>(null)
  useEffect(() => {
    if (!open) return
    const away = (e: MouseEvent) => { if (box.current && e.target instanceof Node && !box.current.contains(e.target)) setOpen(false) }
    document.addEventListener('mousedown', away)
    return () => document.removeEventListener('mousedown', away)
  }, [open])
  const keys = (e: KeyboardEvent) => {
    if (e.key !== 'Escape' || !open) return
    e.stopPropagation()
    setOpen(false)
    button.current?.focus()
  }
  const hidden = ALL_ROW_FIELDS.filter((f) => !fields.includes(f))
  return (
    <div ref={box} className="row-fields" onKeyDown={keys}>
      {open ? (
        <div className="row-fields-panel" role="group" aria-label="Details on each row">
          <div className="t-label" style={{ padding: '4px 8px' }}>Details on each row</div>
          {fields.map((f, i) => {
            const label = ROW_FIELD_LABELS[f]
            return (
              <div key={f} className="row-field">
                <label className="check grow">
                  <input type="checkbox" checked disabled={fields.length <= 1} onChange={() => onChange(toggleField(fields, f))} />{label}
                </label>
                <button type="button" className="icon-btn" aria-label={`Move ${label} up`} disabled={i === 0} onClick={() => onChange(moveField(fields, f, -1))}><Up /></button>
                <button type="button" className="icon-btn" aria-label={`Move ${label} down`} disabled={i === fields.length - 1} onClick={() => onChange(moveField(fields, f, 1))}><Down /></button>
              </div>
            )
          })}
          {hidden.length > 0 ? <hr className="row-fields-rule" /> : null}
          {hidden.map((f) => (
            <div key={f} className="row-field">
              <label className="check grow">
                <input type="checkbox" checked={false} onChange={() => onChange(toggleField(fields, f))} />{ROW_FIELD_LABELS[f]}
              </label>
            </div>
          ))}
        </div>
      ) : null}
      <button ref={button} type="button" className="srow" style={{ color: 'var(--muted)' }} aria-expanded={open} onClick={() => setOpen((o) => !o)}>
        <span className="srow-icon"><Gear /></span>
        <span className="grow clip">Row details: {fields.map((f) => ROW_FIELD_LABELS[f]).join(' · ')}</span>
      </button>
    </div>
  )
}
