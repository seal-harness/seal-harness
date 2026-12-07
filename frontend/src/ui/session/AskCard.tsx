import { useState } from 'react'
import type { ApprovalScope } from '../../core/api/questions'
import { CANCELLING, type Approval, type OpenAsk } from '../../core/sessions/asks'
import { Question } from '../kit/icons'
import { Markdown } from './Markdown'

const Warn = () => (
  <span className="warn" style={{ display: 'flex' }}>
    <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 1.5 L15 14 H1 Z" /></svg>
  </span>
)

function Note({ ask }: { ask: OpenAsk }) {
  const s = ask.state
  const what = ask.approval ? 'approval' : 'question'
  if (s.phase === 'failed') return <span className="t-meta bad" role="status">{s.message} The {what} is still open.</span>
  if (s.phase === 'unknown') {
    return (
      <span className="t-meta warn" role="status">
        {ask.approval ? "Couldn't confirm the decision arrived. If the approval stays, decide again." : "Couldn't confirm the answer arrived. If the question stays, answer again."}
      </span>
    )
  }
  return null
}

const ALIGN_END = { alignItems: 'flex-end' } as const
// Grows with its lines (where the browser can), up to a few, then scrolls.
const GROWS = { fieldSizing: 'content', maxHeight: 200, overflowY: 'auto' } as const

/** The card's own answer field. Its text only ever answers this question. */
function TypedAnswer({ ask, onAnswer }: { ask: OpenAsk; onAnswer: (text: string) => void }) {
  const [text, setText] = useState('')
  const sending = ask.state.phase === 'sending'
  const blank = text.trim() === ''
  const submit = () => { if (!blank && !sending) onAnswer(text.trim()) }
  const id = `ask-answer-${ask.id}`
  return (
    <div className="field">
      <label htmlFor={id}>{ask.options.length > 0 ? 'Or write your own answer' : 'Your answer'}</label>
      <div className="row-12" style={ALIGN_END}>
        <textarea
          id={id}
          className="textarea grow"
          rows={1}
          style={GROWS}
          autoComplete="off"
          value={text}
          onChange={(e) => setText(e.target.value)}
          // Enter sends; Shift+Enter starts a new line. Not while an input method is composing.
          onKeyDown={(e) => { if (e.key === 'Enter' && !e.shiftKey && !e.nativeEvent.isComposing) { e.preventDefault(); submit() } }}
        />
        <button type="button" className="btn" disabled={blank || sending} onClick={submit}>
          {ask.state.phase === 'sending' && ask.state.answer === text.trim() && <span className="spin" aria-hidden="true" />}
          Send answer
        </button>
      </div>
    </div>
  )
}

/** The decisions an approval offers, as the gateway names them. */
const DECISIONS: readonly [ApprovalScope, string][] = [
  ['once', 'Allow once'],
  ['for_session', 'Allow for this session'],
  ['always', 'Always allow'],
  ['rejected', 'Reject'],
]

/** One open approval: the tool that waits to run, its input, and the decisions. */
function ApprovalCard({ ask, approval, agent, onDecide }: { ask: OpenAsk; approval: Approval; agent: string; onDecide: (scope: ApprovalScope) => void }) {
  const s = ask.state
  const sending = s.phase === 'sending'
  return (
    <div className="ask" role="region" aria-label="Approval">
      <div className="ask-head"><Warn /><span className="t-head">{agent} is waiting for your approval</span></div>
      <div className="card-pad col-12">
        <div className="t-body">Run <span className="code">{approval.tool}</span>?</div>
        {approval.input === null
          ? <span className="t-meta">Its input is not shown.</span>
          : <pre className="ask-input mono" aria-label="Input">{approval.input}</pre>}
        {s.phase === 'closed' ? (
          <span className="t-meta" role="status">This approval is no longer open.</span>
        ) : (
          <>
            <div className="row">
              {DECISIONS.map(([scope, label]) => (
                <button
                  key={scope}
                  type="button"
                  className={scope === 'rejected' ? 'btn btn-sm btn-danger' : 'btn btn-sm'}
                  disabled={sending}
                  onClick={() => onDecide(scope)}
                >
                  {sending && s.answer === scope && <span className="spin" aria-hidden="true" />}
                  {label}
                </button>
              ))}
            </div>
            <span className="t-meta">For this session or always: {approval.tool} runs again without asking.</span>
            <Note ask={ask} />
          </>
        )}
      </div>
    </div>
  )
}

/**
 * One open question or approval, pinned above the message box. A question
 * can be cancelled (Cancel, or Esc inside the card) when `onCancel` is given.
 * `hint` says something more about how the answer goes.
 */
export function AskCard({ ask, agent, onAnswer, onDecide, onCancel, hint }: {
  ask: OpenAsk; agent: string; onAnswer: (text: string) => void; onDecide: (scope: ApprovalScope) => void
  onCancel?: () => void
  hint?: string
}) {
  if (ask.approval) return <ApprovalCard ask={ask} approval={ask.approval} agent={agent} onDecide={onDecide} />
  const s = ask.state
  const sending = s.phase === 'sending'
  const cancel = onCancel && s.phase !== 'closed' && !sending ? onCancel : undefined
  return (
    <div
      className="ask is-question"
      role="region"
      aria-label="Question"
      onKeyDown={(e) => { if (e.key === 'Escape' && cancel) { e.preventDefault(); e.stopPropagation(); cancel() } }}
    >
      <div className="ask-head"><span className="acc" style={{ display: 'flex' }}><Question /></span><span className="t-head">{agent} is waiting for your answer</span></div>
      <div className="card-pad col-12">
        <Markdown text={ask.question} />
        {s.phase === 'closed' ? (
          <span className="t-meta" role="status">This question is no longer open.</span>
        ) : (
          <>
            {ask.options.length > 0 && (ask.options.some((o) => o.description) ? (
              <div className="col-4">
                {ask.options.map((o) => (
                  <div key={o.label} className="row" style={{ alignItems: 'baseline' }}>
                    <button type="button" className="btn btn-sm" style={{ flexShrink: 0 }} disabled={sending} onClick={() => onAnswer(o.label)}>
                      {sending && s.answer === o.label && <span className="spin" aria-hidden="true" />}
                      {o.label}
                    </button>
                    {o.description ? <span className="muted" style={{ minWidth: 0, overflowWrap: 'anywhere' }}>{o.description}</span> : null}
                  </div>
                ))}
              </div>
            ) : (
              <div className="row">
                {ask.options.map((o) => (
                  <button key={o.label} type="button" className="btn btn-sm" disabled={sending} onClick={() => onAnswer(o.label)}>
                    {sending && s.answer === o.label && <span className="spin" aria-hidden="true" />}
                    {o.label}
                  </button>
                ))}
              </div>
            ))}
            <TypedAnswer ask={ask} onAnswer={onAnswer} />
            {hint && <span className="t-meta">{hint}</span>}
            {onCancel && (
              <div className="row">
                <button type="button" className="btn btn-sm btn-quiet" disabled={sending} onClick={onCancel}>
                  {sending && s.answer === CANCELLING && <span className="spin" aria-hidden="true" />}
                  Cancel the question
                </button>
                <span className="t-meta">Esc also cancels it. {agent} is told it was cancelled.</span>
              </div>
            )}
            <Note ask={ask} />
          </>
        )}
      </div>
    </div>
  )
}
