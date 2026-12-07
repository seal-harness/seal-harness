import { memo } from 'react'
import { messageTime, type DecisionRow as Row } from '../../core/transcript/messages'
import { Check, Cross } from '../kit/icons'
import { Disclosure } from './Disclosure'
import { Markdown } from './Markdown'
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
 * session.
 *
 * An answered question is a disclosure like the transcript's other blocks:
 * closed it is one line of the question's own words (`preview`), and open it
 * draws the question as the markdown it was written in. Its state is resolved
 * above the row, so the detail level reaches it. A decided approval is not a
 * disclosure — its summary line already says everything the record holds.
 */
export const DecisionRow = memo(function DecisionRow({ row, tabIndex = -1, targeted = false, open: given, onToggle }: {
  row: Row
  tabIndex?: number
  targeted?: boolean
  /** Answered question: the question is shown in full. Resolved above the row. */
  open?: boolean
  onToggle?: (next: boolean) => void
}) {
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
      {row.question !== null ? (
        <Disclosure label="Asked" summary={row.preview ?? undefined} open={given ?? false} onToggle={onToggle}>
          <Markdown text={row.question} />
        </Disclosure>
      ) : null}
      <div className="step">
        <Mark ok={row.ok} />
        <span className="strong nowrap">{row.outcome}</span>
        {row.answer !== null ? <span style={WRAP}>{row.answer}</span> : null}
      </div>
    </article>
  )
})
