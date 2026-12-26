import { useEffect, useState } from 'react'
import { contextText, elapsedText } from '../../core/sessions/model'
import type { SessionStatus } from '../../core/sessions/status'
import { toolCallFigures, type ToolCalls } from '../../core/sessions/toolCalls'
import { clockTime, tokensText } from '../../core/transcript/messages'
import { usePorts } from '../bind/core'
import { Check, Cross } from '../kit/icons'

/** "tool call" for one, "tool calls" otherwise — for the screen-reader labels. */
const callWord = (n: string) => (n === '1' ? 'tool call' : 'tool calls')

/** How long the session has existed, counting each second. */
function SessionAge({ createdAt }: { createdAt: string }) {
  const ports = usePorts()
  const [now, setNow] = useState(() => ports.clock.now())
  useEffect(() => ports.clock.setTimer(1000 - (now % 1000), () => setNow(ports.clock.now())), [now, ports])
  const text = elapsedText(now - Date.parse(createdAt))
  return text ? <span data-clock="" title="How long this session has existed">Session <time dateTime={createdAt}>{text}</time></span> : null
}

/**
 * The line under the message box: only figures the gateway sent; nothing when it sent none.
 * The token figure is the session's total (`tokensTotal`), never the size of the last request.
 * `context`: the last request's size (`tokensUsed`) against the model's context window, when known.
 */
export function StatusBar({ status, offlineSince = null, tokensTotal = null, context = null, createdAt = null, toolCalls = null }: {
  status: SessionStatus; offlineSince?: string | null; tokensTotal?: number | null
  context?: { used: number; window: number | null } | null
  createdAt?: string | null
  /** The session's tool-call tally; nothing is drawn when it counted no call. */
  toolCalls?: ToolCalls | null
}) {
  const tokens = tokensTotal !== null && <span title="Every model call sends the whole conversation again, so this adds up the input and output of all calls">{tokensText(tokensTotal)} used in total</span>
  const window = context && <span title="The last request against the model's context window">Context {contextText(context.used, context.window ?? 0)}</span>
  const age = createdAt && <SessionAge createdAt={createdAt} />
  const figures = toolCallFigures(toolCalls)
  // The counts themselves, not shares: one percent tells you the other, and a
  // count is what a reader can act on. The label says what is counted.
  const tally = figures && (
    <span className="tally-group">
      <span className="tally-label">Tools</span>
      <span className="ok tally" role="img" aria-label={`${figures.ok.text} ${callWord(figures.ok.text)} succeeded`} title={figures.ok.title}><Check />{figures.ok.text}</span>
      <span className="tally-sep">,</span>
      <span className="bad tally" role="img" aria-label={`${figures.failed.text} ${callWord(figures.failed.text)} failed`} title={figures.failed.title}><Cross />{figures.failed.text}</span>
    </span>
  )
  if (offlineSince) {
    return <div className="statusbar">{window}{tokens}{age}{tally}<span className="push">Disconnected since <time dateTime={offlineSince}>{clockTime(offlineSince)}</time></span></div>
  }
  const running = status.state.s === 'working' || status.state.s === 'stopping'
  const since = running && status.since ? clockTime(status.since) : ''
  if (!since && !tokens && !window && !age && !tally) return null
  return (
    <div className="statusbar">
      {window}
      {tokens}
      {age}
      {tally}
      {since && <span className="push">Working since <time dateTime={status.since ?? undefined}>{since}</time></span>}
    </div>
  )
}

/** Under the transcript while a turn runs; names the tool running now, when the gateway said. */
export function WorkingLine({ agent, status, tool = null }: { agent: string; status: SessionStatus; tool?: string | null }) {
  if (status.state.s !== 'working' || status.waiting > 0) return null
  return (
    <div style={{ margin: '0 32px 12px', flexShrink: 0 }}>
      <span className="result is-working">
        <span className="spin" aria-hidden="true" />
        {tool ? <>{agent} is running <span className="code clip">{tool}</span></> : <>{agent} is working. You can stop this turn at any time.</>}
      </span>
    </div>
  )
}
