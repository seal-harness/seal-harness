import { useRef, type KeyboardEvent } from 'react'
import { positionText, stepImage } from '../../core/attachments/viewer'
import type { RowAttachment } from '../../core/transcript/messages'
import { ChevronLeft, ChevronRight, Cross } from '../kit/icons'
import { useModal } from '../kit/useModal'

/**
 * One of a message's images, as large as the window allows, in the browser's
 * own modal dialog. Arrow keys and Previous/Next step through the message's
 * images; Escape, Close or a click beside the image closes it.
 *
 * With `onDownload`, the viewer links to the image nowhere: no new tab, and
 * Download hands over to the page's own download instead of a link.
 */
export function ImageViewer({ images, at, onStep, onClose, onDownload }: {
  images: RowAttachment[]
  at: number
  onStep: (at: number) => void
  onClose: () => void
  onDownload?: (image: RowAttachment) => void
}) {
  const ref = useRef<HTMLDialogElement>(null)
  const close = useRef<HTMLButtonElement>(null)
  useModal(ref, close)
  const image = images[at]
  if (!image) return null
  const many = images.length > 1
  const step = (by: 1 | -1) => onStep(stepImage(at, images.length, by))
  const onKey = (e: KeyboardEvent) => {
    // The transcript behind has its own keys; none of them act while this is open.
    e.stopPropagation()
    if (e.key === 'Escape') {
      e.preventDefault()
      onClose()
    } else if (many && (e.key === 'ArrowRight' || e.key === 'ArrowLeft')) {
      e.preventDefault()
      step(e.key === 'ArrowRight' ? 1 : -1)
    }
  }
  return (
    <dialog ref={ref} className="lightbox" aria-label={image.name} onKeyDown={onKey} onClose={onClose} onCancel={(e) => { e.preventDefault(); onClose() }}>
      <button type="button" className="lightbox-backdrop" tabIndex={-1} aria-hidden="true" onClick={onClose} />
      <div className="lightbox-bar">
        <span className="strong clip" title={image.name}>{image.name}</span>
        {many ? <span className="muted nowrap">{positionText(at, images.length)}</span> : null}
        <span className="row push" style={{ flexShrink: 0 }}>
          {onDownload ? (
            <button type="button" className="btn btn-sm" aria-label={`Download ${image.name}`} onClick={() => onDownload(image)}>Download</button>
          ) : (
            <>
              <a className="btn btn-sm" href={image.view} target="_blank" rel="noopener noreferrer" aria-label={`Open ${image.name} in a new tab`}>Open in new tab</a>
              <a className="btn btn-sm" href={image.download} download={image.name} aria-label={`Download ${image.name}`}>Download</a>
            </>
          )}
          <button ref={close} type="button" className="btn btn-sm" onClick={onClose}><Cross />Close</button>
        </span>
      </div>
      <div className="lightbox-stage">
        {many ? <button type="button" className="btn lightbox-step" aria-label="Previous image" onClick={() => step(-1)}><ChevronLeft /></button> : null}
        <img key={image.key} className="lightbox-image" src={image.view} alt={image.name} decoding="async" />
        {many ? <button type="button" className="btn lightbox-step" aria-label="Next image" onClick={() => step(1)}><ChevronRight /></button> : null}
      </div>
    </dialog>
  )
}
