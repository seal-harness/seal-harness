import { useState } from 'react'
import type { Subagent } from '../../core/api/subagents'
import { causeSentence } from '../../core/setup/causes'
import { group, nest, type AgentsPanel as Panel, type Nested } from '../../core/subagents/panel'
import { useStore } from '../bind/core'

/**
 * The sub-agents panel: what this session started, how each is doing, and what
 * each offers.
 *
 * Rows are a fixed height whatever the state, so the list does not jump as
 * agents start and finish; anything too long ends in an ellipsis rather than
 * wrapping (`.clip`). An agent started by another agent is indented under it.
 *
 * A row whose transcript is gone is still listed — it ran, and its absence is
 * information — but it does not open.
 *
 * In an archived session the agents and their states are still shown; no Stop
 * and no Send again, because an archived session is read-only.
 */

const ASIDE = {
  width: 440,
  flexShrink: 0,
  display: 'flex',
  flexDirection: 'column',
  borderLeft: '1px solid var(--line)',
  background: 'var(--surface)',
  overflowY: 'auto',
} as const

const HEAD = {
  display: 'flex',
  alignItems: 'center',
  justifyContent: 'space-between',
  height: 56,
  padding: '0 16px',
  borderBottom: '1px solid var(--line)',
  flexShrink: 0,
} as const

const ROW = {
  display: 'flex',
  flexDirection: 'column',
  justifyContent: 'center',
  gap: 2,
  // Fixed, so rows never move as agents start and finish.
  height: 64,
  padding: '0 16px',
  borderTop: '1px solid var(--line)',
  overflow: 'hidden',
} as const

const CloseIcon = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" aria-hidden="true">
    <path d="M4 4 L12 12 M12 4 L4 12" />
  </svg>
)

const STATE_WORD: Record<string, string> = {
  starting: 'Starting',
  running: 'Running',
  done: 'Done',
  failed: 'Failed',
  stopped: 'Stopped',
}

/** The one word, and its colour. `null` is a row with no recorded state: no word at all. */
function stateOf(a: Subagent): { word: string | null; colour: string } {
  if (a.state === null) return { word: null, colour: 'var(--t-meta)' }
  switch (a.state) {
    case 'running':
    case 'starting':
      return { word: STATE_WORD[a.state]!, colour: 'var(--acc)' }
    case 'done':
      return { word: STATE_WORD.done!, colour: 'var(--ok)' }
    case 'failed':
      return { word: STATE_WORD.failed!, colour: 'var(--bad)' }
    case 'stopped':
      return { word: STATE_WORD.stopped!, colour: 'var(--warn)' }
  }
}

/** What the row says the agent is doing, or what it reported. One clipped line. */
function activityLine(a: Subagent): string {
  if (a.state === 'running' || a.state === 'starting') {
    return a.activity ? `${a.activity.tool} ${a.activity.line}`.trim() : 'Working'
  }
  if (a.state === 'failed') {
    // The closed vocabulary, as a sentence — never the raw token and never
    // exception text, which the design records as able to carry a vault value.
    return a.cause ? `${causeSentence(a.cause)}.` : 'It did not finish its work.'
  }
  if (a.state === 'stopped') return 'Stopped by you.'
  return 'Finished.'
}

function Row({ row: a, children, archived, onOpen, onStop, onAgain, busy }: {
  row: Subagent
  children?: Nested[]
  archived: boolean
  onOpen: (childSession: string) => void
  onStop: (childSession: string) => void
  onAgain: (childSession: string) => void
  busy: boolean
}) {
  const { word, colour } = stateOf(a)
  const openable = a.transcript === 'available'
  const running = a.state === 'running' || a.state === 'starting'
  const failed = a.state === 'failed'

  const body = (
    <>
      <span className="row clip" style={{ gap: 8 }}>
        <span className="strong clip">{a.agent}</span>
        {word ? <span className="t-meta" style={{ color: colour, flexShrink: 0 }}>{word}</span> : null}
      </span>
      <span className="t-meta clip">{activityLine(a)}</span>
    </>
  )

  return (
    <>
      <div
        data-depth={a.depth}
        style={{ ...ROW, paddingLeft: 16 + (a.depth - 1) * 16 }}
        className={openable ? 'agent-row is-openable' : 'agent-row'}
      >
        <div className="row" style={{ gap: 8, minWidth: 0 }}>
          <div style={{ display: 'flex', flexDirection: 'column', gap: 2, minWidth: 0, flex: 1 }}>
            {openable
              ? <button type="button" className="lrow" style={{ flexDirection: 'column', alignItems: 'flex-start', gap: 2, padding: 0, border: 'none', background: 'none', textAlign: 'left', minWidth: 0 }} onClick={() => onOpen(a.childSession)}>{body}</button>
              : <span title="Its transcript is no longer on disk, so it cannot be opened.">{body}</span>}
          </div>
          {!archived && running
            ? <button type="button" className="btn btn-sm" disabled={busy} onClick={() => onStop(a.childSession)} aria-label={`Stop ${a.agent}`}>Stop</button>
            : null}
          {!archived && failed
            ? <button type="button" className="btn btn-sm" disabled={busy} onClick={() => onAgain(a.childSession)} aria-label={`Send again: ${a.agent}`}>Send again</button>
            : null}
        </div>
        {a.transcript === 'missing'
          ? <span className="t-meta clip" style={{ color: 'var(--warn)' }}>Its transcript is no longer on disk.</span>
          : null}
      </div>
      {children?.map((c) => (
        <Row key={c.row.childSession} row={c.row} children={c.children} archived={archived} onOpen={onOpen} onStop={onStop} onAgain={onAgain} busy={busy} />
      ))}
    </>
  )
}

export function AgentsPanel({ panel, id, onClose, onOpen, archived }: {
  panel: Panel
  /** The panel's DOM id, so the button that opens it can name it with aria-controls. */
  id?: string
  onClose: () => void
  onOpen: (childSession: string) => void
  archived: boolean
}) {
  const state = useStore(panel)
  const [busy, setBusy] = useState(false)
  const act = (f: () => Promise<unknown>) => {
    setBusy(true)
    void f().finally(() => setBusy(false))
  }

  const agents = state.phase === 'ready' ? state.agents : []
  const groups = group(agents)
  const running = nest(groups.running)
  const finished = nest(groups.finished)

  return (
    <aside id={id} style={ASIDE} aria-label="Sub-agents">
      <div style={HEAD}>
        <span className="strong">Sub-agents</span>
        <button type="button" className="btn btn-sm" onClick={onClose} aria-label="Close sub-agents">
          <CloseIcon />
        </button>
      </div>
      {state.phase === 'loading' ? <p className="t-meta" role="status" style={{ margin: '12px 16px' }}>Loading the sub-agents…</p> : null}
      {state.phase === 'failed' ? <p className="t-meta" role="alert" style={{ margin: '12px 16px' }}>{state.message}</p> : null}
      {state.phase === 'ready' && agents.length === 0
        ? <p className="t-meta" style={{ margin: '12px 16px' }}>This session has not started any sub-agents.</p>
        : null}
      {running.length > 0
        ? (
            <section>
              <h3 className="t-meta strong" style={{ margin: '12px 16px 4px' }}>Running <span style={{ float: 'right' }}>{groups.running.length}</span></h3>
              {running.map((n) => (
                <Row key={n.row.childSession} row={n.row} children={n.children} archived={archived} onOpen={onOpen} onStop={(c) => act(() => panel.stop(c))} onAgain={(c) => act(() => panel.again(c))} busy={busy} />
              ))}
            </section>
          )
        : null}
      {finished.length > 0
        ? (
            <section>
              <h3 className="t-meta strong" style={{ margin: '12px 16px 4px' }}>Finished <span style={{ float: 'right' }}>{groups.finished.length}</span></h3>
              {finished.map((n) => (
                <Row key={n.row.childSession} row={n.row} children={n.children} archived={archived} onOpen={onOpen} onStop={(c) => act(() => panel.stop(c))} onAgain={(c) => act(() => panel.again(c))} busy={busy} />
              ))}
            </section>
          )
        : null}
      {state.phase === 'ready' && state.truncated
        ? <p className="t-meta" role="status" style={{ margin: '12px 16px' }}>This session has more sub-agents than this list shows. Open the session's records on disk to see the rest.</p>
        : null}
    </aside>
  )
}
