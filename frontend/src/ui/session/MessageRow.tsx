import { memo } from 'react'
import { formatSize } from '../../core/files/format'
import { clockTime, tokensText, type MessageRow as Row, type RowAttachment } from '../../core/transcript/messages'
import { Markdown } from './Markdown'

/** Images as thumbnails that open the full image in a new tab; other files as a row with a download link. */
function Attached({ files }: { files: RowAttachment[] }) {
  const images = files.filter((f) => f.kind === 'image')
  const others = files.filter((f) => f.kind !== 'image')
  return (
    <div className="col-4" aria-label="Attached files">
      {images.length > 0 && (
        <div className="row" style={{ flexWrap: 'wrap' }}>
          {images.map((f) => (
            <a key={f.key} href={f.view} target="_blank" rel="noopener noreferrer" title={`Open ${f.name} in a new tab`}>
              <img className="att-thumb" src={f.view} alt={f.name} loading="lazy" decoding="async" width={160} height={120} />
            </a>
          ))}
        </div>
      )}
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

const SENDER_CLASS = { you: 'strong', agent: 'strong acc', seal: 'strong bad' } as const
const YOU_STYLE = { color: 'var(--text)' }
// Fits the meta line without making it taller.
const META_BUTTON = { height: 16 }

/**
 * One message: who wrote it, when, and its formatted text. `tabIndex` 0 makes
 * it the transcript's one tab stop. With `onFork`, a reply a fork can start
 * at offers Fork.
 */
export const MessageRow = memo(function MessageRow({ row, agent, tabIndex = -1, onFork }: {
  row: Row; agent: string; tabIndex?: number; onFork?: (at: number) => void
}) {
  const forkAt = row.forkAt
  const time = clockTime(row.at)
  return (
    <article className="msg" data-scroll-key={row.key} tabIndex={tabIndex} aria-label={`Message from ${row.sender ?? agent}`}>
      <div className="msg-meta">
        <span className={SENDER_CLASS[row.from]} style={row.from === 'you' ? YOU_STYLE : undefined}>
          {row.sender ?? agent}
        </span>
        {time ? <time dateTime={row.at} title={new Date(row.at).toLocaleString()}>{time}</time> : null}
        {row.model ? <span className="mono">{row.model}</span> : null}
        {row.tokens !== null ? <span>{tokensText(row.tokens)}</span> : null}
        {onFork && forkAt !== undefined ? (
          <button type="button" className="btn btn-xs btn-quiet push" style={META_BUTTON} aria-label="Fork the session at this reply" title="Start a new session from this point" onClick={() => onFork(forkAt)}>
            Fork
          </button>
        ) : null}
      </div>
      {row.text ? <Markdown text={row.text} streaming={row.streaming} /> : null}
      {row.attachments ? <Attached files={row.attachments} /> : null}
      {row.stopped ? <Stopped at={row.at} /> : null}
    </article>
  )
})
