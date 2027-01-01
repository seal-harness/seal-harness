import { useEffect, useRef, useState } from 'react'
import { dragRect, toFramePixels, type Box, type Rect } from '../../core/capture/region'
import type { GrabbedFrame } from '../../core/capture/screenshot'

const point = (e: { clientX: number; clientY: number }, b: Box) => ({ x: e.clientX - b.left, y: e.clientY - b.top })

/**
 * The frozen-frame overlay: the crosshair, the drag, the live outline and size,
 * and the way out. Mouse-only for the rectangle (Amendment 2); Escape works from
 * the moment the frame freezes, before any pointer event.
 *
 * The <img> is intrinsically sized (no width/height, only max-width/max-height),
 * so its border box IS the painted frame and `getBoundingClientRect()` needs no
 * letterbox correction. The layer is a flex container with a definite height, so
 * the max-height has a box to fit.
 */
export function RegionSelect({ frame, url, onSelect, onCancel }: {
  frame: GrabbedFrame
  url: string
  onSelect: (rect: Rect) => void
  onCancel: () => void
}) {
  const layer = useRef<HTMLDivElement>(null)
  const img = useRef<HTMLImageElement>(null)
  const cancelRef = useRef<HTMLButtonElement>(null)
  const [drag, setDrag] = useState<{ start: { x: number; y: number }; current: { x: number; y: number } } | null>(null)
  const [moved, setMoved] = useState(false)
  const dragging = useRef(false)
  const movedRef = useRef(false)

  useEffect(() => { cancelRef.current?.focus() }, [])

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => { if (e.key === 'Escape') { e.preventDefault(); onCancel() } }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [onCancel])

  const box = (): Box | null => {
    const el = img.current
    if (!el) return null
    const r = el.getBoundingClientRect()
    return { left: r.left, top: r.top, width: r.width, height: r.height }
  }

  const down = (e: React.PointerEvent) => {
    if (e.button !== 0) return
    const b = box()
    if (!b) return
    const p = point(e, b)
    if (p.x < 0 || p.y < 0 || p.x > b.width || p.y > b.height) return
    dragging.current = true
    movedRef.current = false
    setMoved(false)
    setDrag({ start: p, current: p })
    try { layer.current?.setPointerCapture(e.pointerId) } catch { /* jsdom / older engines */ }
  }

  const move = (e: React.PointerEvent) => {
    if (!dragging.current) return
    const b = box()
    if (!b) return
    const p = point(e, b)
    movedRef.current = true
    setMoved(true)
    setDrag((d) => (d ? { ...d, current: p } : d))
  }

  const up = (e: React.PointerEvent) => {
    if (!dragging.current) return
    dragging.current = false
    const b = box()
    const d = drag
    setDrag(null)
    if (!movedRef.current || !b || !d) { if (!movedRef.current) onCancel(); return }
    const rect = dragRect(d.start, point(e, b), { width: b.width, height: b.height })
    if (!rect) { onCancel(); return }
    onSelect(toFramePixels(rect, b, { width: frame.width, height: frame.height }))
  }

  const shown = drag && moved && box()
    ? dragRect(drag.start, drag.current, { width: box()!.width, height: box()!.height })
    : null
  const scale = box() && frame.width > 0 && box()!.width > 0 ? frame.width / box()!.width : 1

  return (
    <div
      ref={layer}
      className="bug-overlay"
      role="dialog"
      aria-modal="true"
      aria-labelledby="bug-region-instruction"
      onPointerDown={down}
      onPointerMove={move}
      onPointerUp={up}
    >
      <div className="card card-pad bug-region-card">
        <span className="t-meta" id="bug-region-instruction">Drag a rectangle. Escape cancels.</span>
        <button ref={cancelRef} type="button" className="btn btn-sm" onClick={onCancel}>Cancel</button>
      </div>
      <div className="bug-region-stage">
        <img ref={img} className="bug-region-frame" src={url} alt="Frozen screen — drag to choose a region" draggable={false} />
        {shown ? (
          <div className="bug-select" aria-hidden="true" style={{ left: shown.x, top: shown.y, width: shown.width, height: shown.height }} />
        ) : null}
        {shown ? (
          <span className="t-meta bug-size" aria-hidden="true">
            {Math.round(shown.width * scale)} × {Math.round(shown.height * scale)} pixels
          </span>
        ) : null}
      </div>
    </div>
  )
}
