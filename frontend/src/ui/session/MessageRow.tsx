import { memo } from 'react'
import { clockTime, tokensText, type MessageRow as Row } from '../../core/transcript/messages'
import { Markdown } from './Markdown'

const SENDER_CLASS = { you: 'strong', agent: 'strong acc', seal: 'strong bad' } as const
const YOU_STYLE = { color: 'var(--text)' }

/** One message: who wrote it, when, and its formatted text. */
export const MessageRow = memo(function MessageRow({ row, agent }: { row: Row; agent: string }) {
  const time = clockTime(row.at)
  return (
    <article className="msg" data-scroll-key={row.key} aria-label={`Message from ${row.sender ?? agent}`}>
      <div className="msg-meta">
        <span className={SENDER_CLASS[row.from]} style={row.from === 'you' ? YOU_STYLE : undefined}>
          {row.sender ?? agent}
        </span>
        {time ? <time dateTime={row.at} title={new Date(row.at).toLocaleString()}>{time}</time> : null}
        {row.model ? <span className="mono">{row.model}</span> : null}
        {row.tokens !== null ? <span>{tokensText(row.tokens)}</span> : null}
      </div>
      <Markdown text={row.text} streaming={row.streaming} />
    </article>
  )
})
