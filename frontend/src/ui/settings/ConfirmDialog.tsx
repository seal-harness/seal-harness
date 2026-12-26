import { useId, type ReactNode } from 'react'
import { Warn } from './icons'

const FIXED = { position: 'fixed', zIndex: 10 } as const

/** A confirm dialog over the page. Cancel has the focus; Escape cancels. */
export function ConfirmDialog({ title, confirm, busy, onConfirm, onCancel, children }: {
  title: ReactNode
  confirm: string
  busy?: boolean
  onConfirm: () => void
  onCancel: () => void
  children: ReactNode
}) {
  const id = useId()
  return (
    <div className="scrim" style={FIXED}>
      <div className="dialog" role="dialog" aria-modal="true" aria-labelledby={id} onKeyDown={(e) => { if (e.key === 'Escape') onCancel() }}>
        <div className="dialog-body">
          <div className="row-12"><span className="warn" role="img" aria-label="Attention" style={{ display: 'flex' }}><Warn /></span><h2 id={id} className="t-head">{title}</h2></div>
          {children}
        </div>
        <div className="dialog-actions">
          <button type="button" className="btn" autoFocus onClick={onCancel}>Cancel</button>
          <button type="button" className="btn btn-danger" disabled={busy} onClick={onConfirm}>{confirm}</button>
        </div>
      </div>
    </div>
  )
}
