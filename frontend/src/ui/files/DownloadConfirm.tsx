import { useEffect, useId, useRef, useState, type KeyboardEvent } from 'react'
import { formatFileSize, partialName } from '../../core/files/format'

const FIXED = { position: 'fixed', zIndex: 10 } as const

/**
 * A file over the download limit: all of it, or only its start, or nothing.
 * Cancel has the focus, Tab stays inside, Escape cancels wherever the focus
 * is, and the focus goes back to `returnTo` (the button that started the
 * download) when the question closes, or else to where it was when it opened.
 */
export function DownloadConfirm({ name, size, limit, returnTo = null, onAll, onStart, onCancel }: {
  name: string
  size: number
  /** Files over this many bytes ask first; it is also how much "only the first" saves. */
  limit: number
  /** Taken when the download was started: that button is disabled while the file is looked up, so it no longer has the focus here. */
  returnTo?: HTMLElement | null
  onAll: () => void
  onStart: () => void
  onCancel: () => void
}) {
  const id = useId()
  const box = useRef<HTMLDivElement>(null)
  const cancelRef = useRef(onCancel)
  cancelRef.current = onCancel
  // Taken while rendering, before Cancel takes the focus.
  const [before] = useState(() => returnTo ?? (document.activeElement instanceof HTMLElement ? document.activeElement : null))
  useEffect(() => {
    const onKey = (e: globalThis.KeyboardEvent) => { if (e.key === 'Escape') { e.preventDefault(); cancelRef.current() } }
    window.addEventListener('keydown', onKey)
    return () => {
      window.removeEventListener('keydown', onKey)
      before?.focus()
    }
  }, [before])
  const keepInside = (e: KeyboardEvent) => {
    if (e.key !== 'Tab' || !box.current) return
    const buttons = [...box.current.querySelectorAll<HTMLElement>('button:not([disabled])')]
    const first = buttons[0]
    const last = buttons[buttons.length - 1]
    if (!first || !last) return
    if (e.shiftKey && document.activeElement === first) { e.preventDefault(); last.focus() }
    else if (!e.shiftKey && document.activeElement === last) { e.preventDefault(); first.focus() }
  }
  return (
    <div className="scrim" style={FIXED}>
      <div ref={box} className="dialog" role="dialog" aria-modal="true" aria-labelledby={id} onKeyDown={keepInside}>
        <div className="dialog-body">
          <h2 id={id} className="t-head">{name} is {formatFileSize(size)}. Download it all?</h2>
          <p className="muted">Files over {formatFileSize(limit)} ask first. It is fetched in checked parts while this page stays open, and kept in the browser's memory until it is saved.</p>
          <p className="t-meta">Only the first {formatFileSize(limit)} is saved, as {partialName(name, limit, size)}. A partial file is unusable for archives, installers or media.</p>
        </div>
        <div className="dialog-actions">
          <button type="button" className="btn" autoFocus onClick={onCancel}>Cancel</button>
          <button type="button" className="btn" onClick={onStart}>Only the first {formatFileSize(limit)}</button>
          <button type="button" className="btn btn-primary" onClick={onAll}>Download all</button>
        </div>
      </div>
    </div>
  )
}
