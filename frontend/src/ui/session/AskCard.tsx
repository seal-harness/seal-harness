import { useState } from 'react'
import { currentAppSession } from '../../core/routes'
import type { OpenAsk } from '../../core/sessions/asks'

const Warn = () => (
  <span className="warn" style={{ display: 'flex' }}>
    <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 1.5 L15 14 H1 Z" /></svg>
  </span>
)

function Note({ ask }: { ask: OpenAsk }) {
  const s = ask.state
  if (s.phase === 'failed') return <span className="t-meta bad" role="status">{s.message} The question is still open.</span>
  if (s.phase === 'unknown') return <span className="t-meta warn" role="status">Couldn't confirm the answer arrived. If the question stays, answer again.</span>
  return null
}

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
      <div className="row-12">
        <input
          id={id}
          className="input grow"
          type="text"
          autoComplete="off"
          value={text}
          onChange={(e) => setText(e.target.value)}
          onKeyDown={(e) => { if (e.key === 'Enter') { e.preventDefault(); submit() } }}
        />
        <button type="button" className="btn" disabled={blank || sending} onClick={submit}>
          {ask.state.phase === 'sending' && ask.state.answer === text.trim() && <span className="spin" aria-hidden="true" />}
          Send answer
        </button>
      </div>
    </div>
  )
}

/** One open question, pinned above the message box. An approval only says it is waiting. */
export function AskCard({ ask, agent, sessionId, onAnswer }: { ask: OpenAsk; agent: string; sessionId: string; onAnswer: (text: string) => void }) {
  if (!ask.answerable) {
    return (
      <div className="ask" role="region" aria-label="Approval">
        <div className="ask-head"><Warn /><span className="t-head">An approval is waiting. <a href={currentAppSession(sessionId)}>Decide it in the current app</a>.</span></div>
      </div>
    )
  }
  const s = ask.state
  const sending = s.phase === 'sending'
  return (
    <div className="ask" role="region" aria-label="Question">
      <div className="ask-head"><Warn /><span className="t-head">{agent} is waiting for your answer</span></div>
      <div className="card-pad col-12">
        <div className="t-body">{ask.question}</div>
        {s.phase === 'closed' ? (
          <span className="t-meta" role="status">This question is no longer open.</span>
        ) : (
          <>
            {ask.options.length > 0 && (
              <div className="row">
                {ask.options.map((o, i) => (
                  <button
                    key={o.label}
                    type="button"
                    className={i === 0 ? 'btn btn-sm btn-primary' : 'btn btn-sm'}
                    title={o.description}
                    disabled={sending}
                    onClick={() => onAnswer(o.label)}
                  >
                    {sending && s.answer === o.label && <span className="spin" aria-hidden="true" />}
                    {o.label}
                  </button>
                ))}
              </div>
            )}
            <TypedAnswer ask={ask} onAnswer={onAnswer} />
            <Note ask={ask} />
          </>
        )}
      </div>
    </div>
  )
}
