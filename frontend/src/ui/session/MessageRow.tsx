import { memo, useEffect, useRef, useState, type MouseEvent } from 'react'
import { formatSize } from '../../core/files/format'
import { clockTime, messageTime, tokensSplitText, type MessageRow as Row, type RowAttachment } from '../../core/transcript/messages'
import { Magnifier } from '../kit/icons'
import { ImageViewer } from './ImageViewer'
import { Markdown } from './Markdown'
import { RowTools } from './RowTools'
import { Disclosure } from './Disclosure'

/** Images as thumbnails that open large in a dialog; other files as a row with a download link. */
function Attached({ files }: { files: RowAttachment[] }) {
  const images = files.filter((f) => f.kind === 'image')
  const others = files.filter((f) => f.kind !== 'image')
  const [shown, setShown] = useState<number | null>(null)
  const thumbs = useRef<(HTMLAnchorElement | null)[]>([])
  // The thumbnail of the image last shown; focus goes back to it once the dialog is gone (the page behind is inert while it is open).
  const returnTo = useRef<number | null>(null)
  const close = () => {
    returnTo.current = shown
    setShown(null)
  }
  useEffect(() => {
    if (shown !== null || returnTo.current === null) return
    thumbs.current[returnTo.current]?.focus()
    returnTo.current = null
  }, [shown])
  // A plain click or Enter opens the dialog; a click with a modifier still opens the link the browser's way.
  const open = (e: MouseEvent, at: number) => {
    if (e.button !== 0 || e.ctrlKey || e.metaKey || e.shiftKey || e.altKey) return
    e.preventDefault()
    setShown(at)
  }
  return (
    <div className="col-4" aria-label="Attached files">
      {images.length > 0 && (
        <div className="row" style={{ flexWrap: 'wrap' }}>
          {images.map((f, i) => (
            <a
              key={f.key}
              ref={(el) => { thumbs.current[i] = el }}
              className="att-open"
              href={f.view}
              target="_blank"
              rel="noopener noreferrer"
              aria-haspopup="dialog"
              aria-label={`View ${f.name}`}
              title={`View ${f.name}`}
              onClick={(e) => open(e, i)}
            >
              <img className="att-thumb" src={f.view} alt={f.name} loading="lazy" decoding="async" width={160} height={120} />
              <span className="att-zoom" aria-hidden="true"><Magnifier /></span>
            </a>
          ))}
        </div>
      )}
      {shown !== null ? <ImageViewer images={images} at={shown} onStep={setShown} onClose={close} /> : null}
      {others.map((f) => (
        <div key={f.key} className="row t-meta" data-attachment="file">
          <span className="clip strong" style={{ maxWidth: 320 }} title={f.name}>{f.name}</span>
          {f.size !== null && <span className="muted nowrap">{formatSize(f.size)}</span>}
          <a href={f.download} download={f.name} aria-label={`Download ${f.name}`}>Download</a>
        </div>
      ))}
    </div>
  )
}

/** Under a reply that was stopped: when, and that it is incomplete. */
function Stopped({ at }: { at: string }) {
  const time = clockTime(at)
  return (
    <div className="step">
      <span className="faint" style={{ display: 'flex' }}>
        <svg width="10" height="10" viewBox="0 0 10 10" fill="none" stroke="currentColor" strokeWidth="1.5" aria-hidden="true"><circle cx="5" cy="5" r="4" /></svg>
      </span>
      <span className="strong">{time ? <>Stopped at <time dateTime={at}>{time}</time></> : 'Stopped'}</span>
      <span className="muted wrap">The reply is incomplete. Work already done isn&apos;t undone.</span>
    </div>
  )
}

const THOUGHT = { whiteSpace: 'pre-wrap', overflowWrap: 'anywhere', margin: 0 } as const

/** What the model thought before it replied, closed until asked for. */
function Thinking({ text }: { text: string }) {
  return (
    <Disclosure label="Thinking">
      <p className="muted" style={THOUGHT}>{text}</p>
    </Disclosure>
  )
}

const SENDER_CLASS = { you: 'strong', agent: 'strong acc', seal: 'strong bad' } as const
const YOU_STYLE = { color: 'var(--text)' }
// Fits the meta line without making it taller.
const META_BUTTON = { height: 16 }

/**
 * One message: who wrote it, when, and its formatted text. `tabIndex` 0 makes
 * it the transcript's one tab stop. With `onFork`, a reply a fork can start
 * at offers Fork. `targeted`: a link the page was opened with leads here.
 */
export const MessageRow = memo(function MessageRow({ row, agent, tabIndex = -1, onFork, targeted = false }: {
  row: Row; agent: string; tabIndex?: number; onFork?: (at: number) => void; targeted?: boolean
}) {
  const forkAt = row.forkAt
  const time = messageTime(row.at)
  const sender = row.sender ?? agent
  if (row.note) {
    return (
      <div role="note" className={targeted ? 'msg msg-note is-target' : 'msg msg-note'} data-scroll-key={row.key} tabIndex={tabIndex} aria-label={row.text}>
        <div className="msg-meta">
          <span className="strong">{sender}</span>
          {time ? <time dateTime={row.at} title={new Date(row.at).toLocaleString()}>{time}</time> : null}
          <span className="muted">{row.text}</span>
          <span className="push" />
          {row.entry !== null ? <RowTools anchor={row.key} entry={row.entry} title={row.text} what="part" /> : null}
        </div>
      </div>
    )
  }
  return (
    <article className={targeted ? 'msg is-target' : 'msg'} data-scroll-key={row.key} tabIndex={tabIndex} aria-label={`Message from ${sender}`}>
      <div className="msg-meta">
        <span className={SENDER_CLASS[row.from]} style={row.from === 'you' ? YOU_STYLE : undefined}>
          {row.sender ?? agent}
        </span>
        {time ? <time dateTime={row.at} title={new Date(row.at).toLocaleString()}>{time}</time> : null}
        {row.model ? <span className="mono">{row.model}</span> : null}
        {row.tokens !== null ? <span>{tokensSplitText(row.tokens, row.split)}</span> : null}
        <span className="push" />
        {row.entry !== null ? <RowTools anchor={row.key} entry={row.entry} title={`Message from ${sender}`} /> : null}
        {onFork && forkAt !== undefined ? (
          <button type="button" className="btn btn-xs btn-quiet" style={META_BUTTON} aria-label="Fork the session at this reply" title="Start a new session from this point" onClick={() => onFork(forkAt)}>
            Fork
          </button>
        ) : null}
      </div>
      {row.thinking?.map((t, i) => <Thinking key={i} text={t} />)}
      {row.text ? <Markdown text={row.text} streaming={row.streaming} /> : null}
      {row.attachments ? <Attached files={row.attachments} /> : null}
      {row.stopped ? <Stopped at={row.at} /> : null}
    </article>
  )
})
