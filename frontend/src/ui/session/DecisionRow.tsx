import { memo } from 'react'
import { messageTime, type DecisionRow as Row } from '../../core/transcript/messages'
import { Check, Cross } from '../kit/icons'
import { RowTools } from './RowTools'

const MARK = { display: 'flex' }
const WRAP = { minWidth: 0, overflowWrap: 'anywhere', whiteSpace: 'pre-wrap', padding: '6px 0' } as const

function Mark({ ok }: { ok: boolean }) {
  return ok
    ? <span className="ok" role="img" aria-label="Done" style={MARK}><Check /></span>
    : <span className="bad" role="img" aria-label="Not done" style={MARK}><Cross /></span>
}

function Time({ at, prefix }: { at: string; prefix: string }) {
  const time = messageTime(at)
  return time ? <time dateTime={at} title={new Date(at).toLocaleString()}>{prefix}{time}</time> : null
}

/**
 * A question answered, or an approval decided, where it happened in the
 * session. Everything shown is text, never formatted.
 */
export const DecisionRow = memo(function DecisionRow({ row, tabIndex = -1, targeted = false }: { row: Row; tabIndex?: number; targeted?: boolean }) {
  const cls = targeted ? 'msg is-target' : 'msg'
  if (row.tool !== null) {
    return (
      <article className={cls} data-scroll-key={row.key} tabIndex={tabIndex} aria-label={`Approval: ${row.outcome}`}>
        <div className="step">
          <Mark ok={row.ok} />
          <span className="strong nowrap">{row.outcome}</span>
          <span className="muted nowrap"><Time at={row.at} prefix="at " /></span>
          <span className="mono nowrap">{row.tool}</span>
          {row.input ? <span className="mono muted clip" title={row.input}>{row.input}</span> : null}
          <span className="push" />
          <RowTools anchor={row.key} entry={row.entry} title={`Approval: ${row.outcome}`} what="decision" />
        </div>
      </article>
    )
  }
  return (
    <article className={cls} data-scroll-key={row.key} tabIndex={tabIndex} aria-label={`Question: ${row.outcome}`}>
      <div className="msg-meta">
        <span className="strong" style={{ color: 'var(--text)' }}>Question</span>
        <Time at={row.at} prefix="" />
        <span className="push" />
        <RowTools anchor={row.key} entry={row.entry} title={`Question: ${row.outcome}`} what="question" forkAt={row.forkAt} />
      </div>
      {row.question !== null ? <div className="msg-body" style={{ whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' }}>{row.question}</div> : null}
      <div className="step">
        <Mark ok={row.ok} />
        <span className="strong nowrap">{row.outcome}</span>
        {row.answer !== null ? <span style={WRAP}>{row.answer}</span> : null}
      </div>
    </article>
  )
})
