import { useId, useState, type ReactNode } from 'react'
import type { ApprovalScope } from '../../core/api/questions'
import { formatsMarkdown } from '../../core/markdown/parse'
import { CANCELLING, type Approval, type OpenAsk } from '../../core/sessions/asks'
import { ChevronDown, ChevronRight, Question } from '../kit/icons'
import { Markdown } from './Markdown'

// Read by assistive technology only, never drawn: inline, like the transcript's own UNSEEN
// object. `hidden`/`display:none` would remove it from assistive technology as well as sight.
const UNSEEN = { position: 'absolute', width: 1, height: 1, overflow: 'hidden', clip: 'rect(0 0 0 0)', whiteSpace: 'nowrap' } as const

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

/** How a card's header is folded, or null when there is nothing worth folding away. */
type Fold = { open: boolean; onToggle: () => void } | null

/**
 * A card's header: who waits, and the one control that folds the card away.
 *
 * The card sits in the dock above the message box, outside the part of the page
 * that scrolls, so a long question leaves very little transcript to read. Folding
 * it down to this line gives that room back for as long as the person needs it,
 * without answering, cancelling or otherwise touching the question.
 *
 * Folded, the header carries a one-line summary of what it folded away — the
 * question, or the tool an approval would run. The body that said it is gone, and
 * the longer the question the likelier the person cannot recall the line they need
 * while they read. A header saying only "waiting for your answer" would leave them
 * guessing at the one thing the fold hid.
 *
 * The control follows the turn-work row's pattern: a short, stable accessible
 * name, announced on every press, with what the press does in a description that
 * flips with the state. A waiting question opens unfolded, because it is the thing
 * the page is for; the fold is the person's choice, never the default.
 */
function AskHead({ icon, title, summary, what, fold, bodyId, extra }: {
  icon: ReactNode
  title: string
  /** What the header says instead of the body it has folded away. */
  summary: string
  what: 'question' | 'approval'
  fold: Fold
  /** The body this control folds; it is in the page only while the card is open. */
  bodyId: string
  /** More controls for the header, before the fold: a question's view switch. */
  extra?: ReactNode
}) {
  const id = useId()
  const says = fold?.open
    ? `Collapse the ${what} to read the transcript.`
    : `Expand the ${what} to ${what === 'question' ? 'answer it' : 'decide it'}.`
  return (
    <div className="ask-head">
      {icon}
      <span className="t-head">{title}</span>
      {fold?.open === false ? <span className="muted clip grow">{summary}</span> : null}
      {/* The header's own controls: the card's view switch, when it has one, then the
          fold. While the card is open they are pushed to the right; folded, the summary
          beside the title has taken the room instead. */}
      {extra !== undefined && <div className={`row${fold?.open !== false ? ' push' : ''}`}>{extra}</div>}
      {fold && (
        <button
          type="button"
          className={`icon-btn${fold.open && extra === undefined ? ' push' : ''}`}
          aria-expanded={fold.open}
          aria-controls={fold.open ? bodyId : undefined}
          // Distinct from "Cancel the question" and the decision buttons: a voice-control
          // user says this name alone, and "Question" alone matched two controls.
          aria-label={`${what === 'question' ? 'Question' : 'Approval'} details`}
          aria-describedby={id}
          title={says}
          onClick={fold.onToggle}
        >
          {fold.open ? <ChevronDown /> : <ChevronRight />}
        </button>
      )}
      {fold && <span id={id} style={UNSEEN}>{says}</span>}
    </div>
  )
}

// The question as written: its own line breaks, and nothing wider than the card.
const RAW = { whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' } as const

/** How a question's text is shown: formatted, or as written. */
type QuestionView = 'rendered' | 'raw'

const VIEWS: readonly [QuestionView, string][] = [
  ['rendered', 'Rendered'],
  ['raw', 'Raw'],
]

/**
 * The switch between a question's formatted text and the Markdown as the agent
 * wrote it. Two chips, one pressed, as the file view switches between a file's
 * rendered page and its source: a question is often a list or a table, and one
 * that reads badly formatted can be checked against the text it came from.
 *
 * It sits in the card's header, beside the fold control: in the body it took a
 * row of its own above the question, and the card sits above the message box
 * where every row costs the transcript one.
 *
 * Shown only when the two views would read differently (`formatsMarkdown`): a
 * one-line question formats to itself, and a control that cannot change what is
 * read is noise on a card that takes the transcript's room while it waits. And
 * only while the card is open: folded, the question is not on the page for the
 * switch to change.
 */
function QuestionViewSwitch({ view, onView }: { view: QuestionView; onView: (view: QuestionView) => void }) {
  return (
    <div className="row" role="group" aria-label="Show the question as" style={{ gap: 4 }}>
      {VIEWS.map(([v, label]) => (
        <button
          key={v}
          type="button"
          className={`chip${view === v ? ' is-active' : ''}`}
          aria-pressed={view === v}
          onClick={() => onView(v)}
        >
          {label}
        </button>
      ))}
    </div>
  )
}

const ALIGN_END = { alignItems: 'flex-end' } as const
// Grows with its lines (where the browser can), up to a few, then scrolls.
const GROWS = { fieldSizing: 'content', maxHeight: 200, overflowY: 'auto' } as const

/**
 * The card's own answer field. Its text only ever answers this question, and it
 * lives in the card rather than here so that folding the card away — which takes
 * this field out of the page — does not throw away an answer half typed.
 */
function TypedAnswer({ ask, text, onText, onAnswer }: {
  ask: OpenAsk
  text: string
  onText: (text: string) => void
  onAnswer: (text: string) => void
}) {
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
          onChange={(e) => onText(e.target.value)}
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
function ApprovalCard({ ask, approval, agent, onDecide, fold, bodyId }: {
  ask: OpenAsk
  approval: Approval
  agent: string
  onDecide: (scope: ApprovalScope) => void
  fold: Fold
  bodyId: string
}) {
  const s = ask.state
  const sending = s.phase === 'sending'
  return (
    <div className="ask" role="region" aria-label="Approval">
      <AskHead
        icon={<Warn />}
        title={`${agent} is waiting for your approval`}
        summary={`Run ${approval.tool}?`}
        what="approval"
        fold={fold}
        bodyId={bodyId}
      />
      {fold?.open !== false && (
        <div id={bodyId} className="card-pad col-12">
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
      )}
    </div>
  )
}

/**
 * One open question or approval, pinned above the message box. A question
 * can be cancelled (Cancel, or Esc inside the card) when `onCancel` is given.
 * `hint` says something more about how the answer goes.
 *
 * The header folds the card away to that one line, to give the transcript its
 * room back. The fold stays where the person put it while the question answers,
 * fails or closes underneath it, and the answer being typed stays with the card.
 */
export function AskCard({ ask, agent, onAnswer, onDecide, onCancel, hint }: {
  ask: OpenAsk; agent: string; onAnswer: (text: string) => void; onDecide: (scope: ApprovalScope) => void
  onCancel?: () => void
  hint?: string
}) {
  // Folded by the person, or unfolded by us: a question that closed, or an answer that
  // failed, is news the card owes them, and news inside a folded body is not delivered.
  const [open, setOpen] = useState(true)
  const [was, setWas] = useState(ask.state.phase)
  const phase = ask.state.phase
  if (phase !== was) {
    setWas(phase)
    if (phase === 'failed' || phase === 'unknown' || phase === 'closed') setOpen(true)
  }
  // Held here, not in the field: folding the card takes the field out of the page.
  const [text, setText] = useState('')
  // Held here too: folding puts the switch away with the text it changes, and the
  // choice is the person's while the question stays open.
  const [view, setView] = useState<QuestionView>('rendered')
  const bodyId = useId()
  // A card the server has closed says only that, in one line: there is nothing to
  // fold, and a fold control beside a single sentence is noise. It is also what
  // brings the notice back if the card was folded when the question closed.
  const foldable = ask.state.phase !== 'closed'
  const fold: Fold = foldable ? { open, onToggle: () => setOpen((o) => !o) } : null
  if (ask.approval) {
    return <ApprovalCard ask={ask} approval={ask.approval} agent={agent} onDecide={onDecide} fold={fold} bodyId={bodyId} />
  }
  const s = ask.state
  const sending = s.phase === 'sending'
  // Only a question whose formatting changes what is read gets the switch; a closed
  // card says only that it is closed, and carries no control to press.
  const switchable = s.phase !== 'closed' && formatsMarkdown(ask.question)
  // Only while the card is open: folding puts the cancellation out of sight, and Esc
  // is the key that dismisses menus and dialogs. Cancelling a question nobody can see
  // is not what a stray press should do.
  const cancel = fold?.open !== false && onCancel && s.phase !== 'closed' && !sending ? onCancel : undefined
  return (
    <div
      className="ask is-question"
      role="region"
      aria-label="Question"
      onKeyDown={(e) => { if (e.key === 'Escape' && cancel) { e.preventDefault(); e.stopPropagation(); cancel() } }}
    >
      <AskHead
        icon={<span className="acc" style={{ display: 'flex' }}><Question /></span>}
        title={`${agent} is waiting for your answer`}
        summary={ask.question}
        what="question"
        fold={fold}
        bodyId={bodyId}
        extra={switchable && fold?.open !== false ? <QuestionViewSwitch view={view} onView={setView} /> : undefined}
      />
      {fold?.open !== false && (
        <div id={bodyId} className="card-pad col-12">
          {view === 'rendered'
            ? <Markdown text={ask.question} />
            : <div className="t-body" style={RAW}>{ask.question}</div>}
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
              <TypedAnswer ask={ask} text={text} onText={setText} onAnswer={onAnswer} />
              {hint && <span className="t-meta">{hint}</span>}
              {cancel && (
                <div className="row">
                  <button type="button" className="btn btn-sm btn-quiet" disabled={sending} onClick={cancel}>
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
      )}
    </div>
  )
}
