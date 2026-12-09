import { memo, useEffect, useRef, useState, type MouseEvent } from 'react'
import { formatSize } from '../../core/files/format'
import { clockTime, messageTime, tokensSplitText, type MessageRow as Row, type RowAttachment } from '../../core/transcript/messages'
import { senderLabel, senderTitle } from '../../core/transcript/origin'
import { firstLine } from '../../core/transcript/tools'
import { Magnifier } from '../kit/icons'
import { ImageViewer } from './ImageViewer'
import { Markdown } from './Markdown'
import { RowTools } from './RowTools'
import { AppLink } from '../kit/AppLink'
import { copyText } from '../platform/clipboard'
import { usePorts } from '../bind/core'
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

/**
 * What the model thought before it replied, closed until asked for; closed,
 * the first line of it says whether the rest is worth opening.
 */
function Thinking({ text, open, onToggle }: { text: string; open: boolean; onToggle: () => void }) {
  return (
    <Disclosure label="Thinking" summary={firstLine(text)} open={open} onToggle={onToggle}>
      <p className="muted" style={THOUGHT}>{text}</p>
    </Disclosure>
  )
}

/** A thinking block the row decides about itself, used where no level is resolved above it. */
function OwnThinking({ text }: { text: string }) {
  return (
    <Disclosure label="Thinking" summary={firstLine(text)}>
      <p className="muted" style={THOUGHT}>{text}</p>
    </Disclosure>
  )
}

/** The date a day's first row begins, above the row rather than inside its metadata line. */
function DayBreak({ day }: { day: string }) {
  return (
    <div className="row-12" role="separator" aria-label={`A new day, ${day}`}>
      <span className="t-meta nowrap">{day}</span>
      <span className="divider grow" />
    </div>
  )
}

/**
 * How each sender's name reads. Accent is this session's own agent and `bad` is
 * Seal (a failure, a note), so another session's agent gets neither: it is
 * neither this session's work nor an alarm, just a different party speaking.
 */
/**
 * A message another session sent: its sender, as a link to that session, and a
 * copy button for the session id.
 *
 * The heading carries the name a reader recognises — the name someone gave the
 * session, else the agent that sent it — because the id is the least useful
 * thing to lead with. The id is still how you act on the message, so it is one
 * click away: the copy button's tooltip shows it, and the link opens the session.
 */
function SenderOrigin({ origin, label }: { origin: NonNullable<Row['origin']>; label: string }) {
  const ports = usePorts()
  const [copied, setCopied] = useState<boolean | null>(null)
  useEffect(() => (copied === null ? undefined : ports.clock.setTimer(2000, () => setCopied(null))), [copied, ports])
  return (
    <>
      <AppLink className="msg-sender strong" to={{ page: 'session', id: origin.id }} title={senderTitle(origin)}>{label}</AppLink>
      <button
        type="button"
        className="btn btn-xs msg-copy"
        aria-label={copied === true ? 'Session id copied' : `Copy the sending session id, ${origin.id}`}
        title={copied === true ? 'Copied' : `Copy session id: ${origin.id}`}
        onClick={() => void copyText(origin.id).then(setCopied)}
      >
        {copied === true ? 'Copied' : copied === false ? "Couldn't copy" : 'ID'}
      </button>
    </>
  )
}

const SENDER_CLASS = { you: 'strong', session: 'strong muted', agent: 'strong acc', seal: 'strong bad' } as const
const YOU_STYLE = { color: 'var(--text)' }

/**
 * The row's classes: a note from Seal is its own small line, and your own
 * message sits on the right. A message another session sent sits on the LEFT:
 * the right edge is the operator's, and nothing else may wear it.
 */
function rowClass(row: Row, targeted: boolean): string {
  const kind = row.note ? ' msg-note' : row.from === 'you' ? ' is-you' : row.from === 'session' ? ' is-session' : ''
  return `msg${kind}${targeted ? ' is-target' : ''}`
}

/**
 * One message: who wrote it, when, and its formatted text. `tabIndex` 0 makes
 * it the transcript's one tab stop. A message a fork can start at offers to
 * branch the session from it. `targeted`: a link the page was opened with leads here.
 */
export const MessageRow = memo(function MessageRow({ row, agent, tabIndex = -1, targeted = false, thought, onToggleThought, detail = 3, header = false }: {
  row: Row
  agent: string
  tabIndex?: number
  targeted?: boolean
  /** Per thinking block: whether it is open. Resolved above, so a level change reaches it. */
  thought?: readonly boolean[]
  /** A thinking block's own control was used. Overrides the level for that block alone. */
  onToggleThought?: (i: number) => void
  /**
   * The position in force. Metadata is shown only at the last one, and the time only where
   * it is the turn's first row — but `RowTools` is shown at every position, because forking
   * must stay reachable.
   */
  detail?: number
  /** This row wears the turn's time at positions 1 and 2. */
  header?: boolean
}) {
  const time = messageTime(row.at)
  const sender = row.sender ?? agent
  if (row.note) {
    return (
      <article className={rowClass(row, targeted)} data-scroll-key={row.key} tabIndex={tabIndex} aria-label={row.text}>
        <div className="msg-meta">
          <span className="strong">{sender}</span>
          {(detail >= 3 || header) && time ? <time dateTime={row.at} title={new Date(row.at).toLocaleString()}>{time}</time> : null}
          <span className="muted">{row.text}</span>
          <span className="push" />
          {row.entry !== null ? <RowTools anchor={row.key} entry={row.entry} title={row.text} what="part" /> : null}
        </div>
      </article>
    )
  }
  // A message from another session is named by that session, from the origin the
  // page resolved (its name, else its agent, else its id) — `row.sender` holds the
  // id alone, because the lists can arrive after the row was built.
  const shownSender = row.from === 'session' ? senderLabel(row.origin) : (row.sender ?? agent)
  const fromLabel =
    row.from === 'you' ? `Message from ${sender}`
      : row.from === 'session' ? `Message from another session, ${shownSender}`
      : `Message from ${sender}`
  /**
   * The reader's own message says only "You", which is plain from where it stands: a line
   * above it repeating it cost a whole row of the transcript, so the line goes and what it
   * carried — the time, and the row's tools — ends the message instead. A name from a chat
   * channel is not repeating anything; it says which person wrote, so that keeps its line.
   *
   * Read from the row's own fact, never by comparing the display name to the string "You":
   * a person on a chat channel can be called that, and their message would then lose their
   * name and be shown as the reader's own. `from: 'session'` is a specific other session,
   * never the reader, so it keeps its line and its heading.
   */
  const mine = row.genericSender === true
  /**
   * When it was written. A message of the reader's own always opens a turn, so the time is
   * always its own — that is what "timestamps at each turn's start" means, at every position,
   * and it is also what keeps the row the same height when the level moves: model and token
   * detail never attach to this row, so the line below the text carries the same two things
   * whatever the position.
   */
  const when = (mine || detail >= 3 || header) && time ? <time dateTime={row.at} title={new Date(row.at).toLocaleString()}>{time}</time> : null
  const tools = row.entry !== null ? <RowTools anchor={row.key} entry={row.entry} title={fromLabel} forkAt={row.forkAt} /> : null
  return (
    <article className={rowClass(row, targeted)} data-scroll-key={row.key} tabIndex={tabIndex} aria-label={fromLabel}>
      {row.dayChange ? <DayBreak day={row.dayChange} /> : null}
      {mine ? null : (
        <div className="msg-meta">
          {row.from === 'session' && row.origin
            ? <SenderOrigin origin={row.origin} label={shownSender} />
            : (
              <span className={SENDER_CLASS[row.from]} style={row.from === 'you' ? YOU_STYLE : undefined}>
                {shownSender}
              </span>
            )}
          {when}
          {/* Model and tokens are the detail the last position adds; `RowTools` below is not. */}
          {detail >= 3 && row.model ? <span className="mono">{row.model}</span> : null}
          {detail >= 3 && row.tokens !== null ? <span>{tokensSplitText(row.tokens, row.split)}</span> : null}
          <span className="push" />
          {tools}
        </div>
      )}
      {row.thinking?.map((t, i) => (
        thought === undefined
          // Nothing above resolves these blocks (the fork page, and callers that pass no level):
          // the part keeps its own state, as it always did.
          ? <OwnThinking key={`${row.key}:think:${i}`} text={t} />
          : <Thinking key={`${row.key}:think:${i}`} text={t} open={thought[i] ?? false} onToggle={() => onToggleThought?.(i)} />
      ))}
      {row.text ? <Markdown text={row.text} streaming={row.streaming} /> : null}
      {row.attachments ? <Attached files={row.attachments} /> : null}
      {row.stopped ? <Stopped at={row.at} /> : null}
      {mine && (when !== null || tools !== null) ? (
        <div className="msg-foot">
          {when}
          {tools}
        </div>
      ) : null}
    </article>
  )
})
