import type { OpenAsk } from '../../core/sessions/asks'

const Warn = () => (
  <span className="warn" style={{ display: 'flex' }}>
    <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 1.5 L15 14 H1 Z" /></svg>
  </span>
)

/** One open question, pinned above the message box. An approval only says it is waiting. */
export function AskCard({ ask, agent }: { ask: OpenAsk; agent: string }) {
  if (!ask.answerable) {
    return (
      <div className="ask" role="region" aria-label="Approval">
        <div className="ask-head"><Warn /><span className="t-head">An approval is waiting. Decide it in the current app.</span></div>
      </div>
    )
  }
  return (
    <div className="ask" role="region" aria-label="Question">
      <div className="ask-head"><Warn /><span className="t-head">{agent} is waiting for your answer</span></div>
      <div className="card-pad col-12">
        <div className="t-body">{ask.question}</div>
        {ask.options.length > 0 && (
          <div className="row">
            {ask.options.map((o, i) => (
              <button key={o.label} type="button" className={i === 0 ? 'btn btn-sm btn-primary' : 'btn btn-sm'} title={o.description}>
                {o.label}
              </button>
            ))}
          </div>
        )}
      </div>
    </div>
  )
}
