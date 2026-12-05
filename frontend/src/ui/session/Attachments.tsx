import { useEffect, useRef, useState, type ClipboardEvent, type DragEvent } from 'react'
import { uploadAttachment, type LocalFile } from '../../core/api/attachments'
import { formatSize } from '../../core/files/format'
import { attachmentLimits } from '../../core/attachments/limits'
import { createTray, type Chip, type Tray } from '../../core/attachments/tray'
import { usePorts, useStore } from '../bind/core'
import { useLive } from '../bind/live'

const Cross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" aria-hidden="true"><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)
const Clip = () => (
  <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M13 7.5 L8 12.5 A3 3 0 0 1 3.5 8 L9 2.5 A2 2 0 0 1 12 5.5 L6.5 11 A1 1 0 0 1 5 9.5 L10 4.5" /></svg>
)

/**
 * Keeps the attachment limits a tray checks against current, loaded when the
 * box first opens and re-read when the gateway says they changed. The tray
 * itself is built where it must outlive the page (see `newSession`).
 */
export function useTrayLimits(): void {
  const ports = usePorts()
  const live = useLive()
  const limits = attachmentLimits(ports)
  useEffect(() => { limits.need(); return limits.follow(live) }, [limits, live])
}

/** A tray of files for one message box, uploading to `sessionId` (or waiting for one). */
export function useTray(sessionId: string | null): Tray {
  const ports = usePorts()
  const [tray] = useState(() => createTray({
    upload: (sid, file, uploadId, onProgress) => uploadAttachment(ports, sid, file, uploadId, onProgress),
    newId: ports.ids.next,
    limits: attachmentLimits(ports).limits,
    limitsReady: attachmentLimits(ports).ready,
  }, sessionId))
  useTrayLimits()
  return tray
}

const local = (f: File): LocalFile => ({ name: f.name || 'pasted-image', size: f.size, type: f.type, bytes: f })
const hasFiles = (e: DragEvent) => Array.from(e.dataTransfer.types).includes('Files')

/**
 * Drop and paste for a message box. While files are dragged over it, the
 * box shows where they land. A file dropped beside the box is ignored
 * rather than opened by the browser in place of the app.
 */
export function useDropAndPaste(tray: Tray, enabled: boolean) {
  const [over, setOver] = useState(false)
  const depth = useRef(0)
  useEffect(() => {
    if (!enabled) return
    const stray = (e: globalThis.DragEvent) => { if (e.dataTransfer?.types.includes('Files')) e.preventDefault() }
    window.addEventListener('dragover', stray)
    window.addEventListener('drop', stray)
    return () => { window.removeEventListener('dragover', stray); window.removeEventListener('drop', stray) }
  }, [enabled])
  const reset = () => { depth.current = 0; setOver(false) }
  return {
    over: enabled && over,
    zone: enabled ? {
      onDragEnter: (e: DragEvent) => { if (!hasFiles(e)) return; e.preventDefault(); depth.current++; setOver(true) },
      onDragOver: (e: DragEvent) => { if (!hasFiles(e)) return; e.preventDefault(); e.dataTransfer.dropEffect = 'copy' },
      onDragLeave: (e: DragEvent) => { if (!hasFiles(e)) return; depth.current = Math.max(0, depth.current - 1); if (depth.current === 0) setOver(false) },
      onDrop: (e: DragEvent) => {
        if (!hasFiles(e)) return
        e.preventDefault()
        reset()
        tray.add(Array.from(e.dataTransfer.files, local))
      },
    } : {},
    onPaste: (e: ClipboardEvent) => {
      if (!enabled) return
      const files = Array.from(e.clipboardData.files)
      if (files.length === 0) return
      // Text pasted together with a picture of it (from an office app) stays text.
      if (e.clipboardData.types.includes('text/plain')) return
      e.preventDefault()
      tray.add(files.map(local))
    },
  }
}

/** A button that opens the file picker: the way in for keyboards and screen readers. */
export function AttachButton({ tray, disabled = false }: { tray: Tray; disabled?: boolean }) {
  const input = useRef<HTMLInputElement>(null)
  return (
    <>
      <input
        ref={input}
        type="file"
        multiple
        hidden
        tabIndex={-1}
        aria-hidden="true"
        onChange={(e) => { tray.add(Array.from(e.target.files ?? [], local)); e.target.value = '' }}
      />
      <button type="button" className="btn btn-sm" disabled={disabled} onClick={() => input.current?.click()}>
        <Clip />Attach files
      </button>
    </>
  )
}

function stateText(c: Chip, waitsForSession: boolean): string {
  switch (c.state.s) {
    case 'queued': return waitsForSession ? 'Uploads on start' : 'Waiting'
    case 'uploading': return `Uploading ${c.state.total > 0 ? Math.min(100, Math.round((c.state.sent / c.state.total) * 100)) : 0}%`
    case 'done': return 'Ready'
    case 'failed': return 'Not uploaded'
    case 'unsure': return 'Not confirmed'
  }
}

/** The files attached so far, each with its own progress or failure, and who gets the images. */
export function AttachedFiles({ tray, provider, waitsForSession = false }: {
  tray: Tray
  /** The provider that receives images; null when it isn't known. */
  provider: string | null
  /** On the new-session page files upload once the session exists. */
  waitsForSession?: boolean
}) {
  const { chips, refused } = useStore(tray)
  if (chips.length === 0 && refused.length === 0) return null
  const problems = chips.filter((c) => c.state.s === 'failed' || c.state.s === 'unsure' || c.note)
  const images = chips.some((c) => (c.state.s === 'done' ? c.state.attachment.kind : c.kind) === 'image')
  return (
    <div className="col-4" style={{ padding: '0 16px 8px' }}>
      {chips.length > 0 && (
        <ul className="tags" aria-label="Attached files" style={{ listStyle: 'none', margin: 0, padding: 0 }}>
          {chips.map((c) => {
            const bad = c.state.s === 'failed' || c.state.s === 'unsure'
            const kind = c.state.s === 'done' ? c.state.attachment.kind : c.kind
            return (
              <li key={c.key} className={bad ? 'tag is-bad' : 'tag'} aria-label={`${c.name}, ${formatSize(c.size)}, ${kind}: ${stateText(c, waitsForSession)}`}>
                {c.state.s === 'uploading' && <span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />}
                <span className="clip" style={{ maxWidth: 220 }} title={c.name}>{c.name}</span>
                <span className="t-meta muted nowrap">{formatSize(c.size)} · {kind === 'image' ? 'Image' : 'File'} · {stateText(c, waitsForSession)}</span>
                {bad && <button type="button" className="btn btn-xs" onClick={() => tray.retry(c.key)} aria-label={`Retry ${c.name}`}>Retry</button>}
                <button type="button" className="tag-x" aria-label={`Remove ${c.name}`} onClick={() => tray.remove(c.key)}><Cross /></button>
              </li>
            )
          })}
        </ul>
      )}
      {problems.map((c) => (
        <span key={c.key} className={c.state.s === 'failed' || c.state.s === 'unsure' ? 't-meta bad' : 't-meta muted'} role="status">
          {c.name}: {c.state.s === 'failed' || c.state.s === 'unsure' ? c.state.why : c.note}
        </span>
      ))}
      {refused.length > 0 && (
        <span className="row" role="status">
          <span className="t-meta bad">{refused.join(' ')}</span>
          <button type="button" className="btn btn-xs" onClick={tray.dismiss}>Dismiss</button>
        </span>
      )}
      {chips.length > 0 && (
        <span className="t-meta muted">
          {images ? `Images go to ${provider ?? 'the default provider'}. ` : ''}Attached files are not kept if the page reloads.
        </span>
      )}
    </div>
  )
}

/** The outline shown over a message box while files are dragged onto it. */
export function DropHint({ over }: { over: boolean }) {
  if (!over) return null
  return (
    <div className="drop-zone" aria-hidden="true">
      <span className="t-label">Drop files to attach them</span>
    </div>
  )
}
