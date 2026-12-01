import { useEffect, useRef, useState } from 'react'
import type { Result } from '../../core/api/client'
import { createFork, sendMessage } from '../../core/api/sessions'
import type { Drafts } from '../../core/drafts/drafts'
import { createResource } from '../../core/resources/resource'
import { format, type Route } from '../../core/routes'
import { agentName } from '../../core/sessions/agentName'
import { copiedEntries } from '../../core/sessions/fork'
import { createStart, type StartState } from '../../core/sessions/start'
import { getWholeTranscript } from '../../core/transcript/load'
import { clockTime, messageRows, type MessageRow as Row, type TranscriptRow } from '../../core/transcript/messages'
import { findSession, sessionTitle, type Lists } from '../../core/wire/session'
import { usePorts, useStore } from '../bind/core'
import { navigate } from '../shell/router'
import { DecisionRow } from './DecisionRow'
import { MessageRow } from './MessageRow'
import { Outcome } from './NewSessionPage'
import { PreambleRow } from './PreambleRow'
import { StepsRow } from './StepsRow'

const Warn = () => <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 1.5 L15 14 H1 Z" /></svg>
const ROWS = { display: 'flex', flexDirection: 'column', gap: 20 } as const

/** The draft's key beside the sessions' own drafts. */
export const forkDraftKey = (id: string, at: number) => `fork:${id}:${at}`

/** Where the fork starts: the copied reply, said plainly. */
function pointText(rows: readonly TranscriptRow[], at: number, agent: string): string {
  const reply = rows.filter((r): r is Row => r.kind === 'message').find((r) => r.forkAt === at)
  if (!reply) return 'The original session is not changed.'
  const time = clockTime(reply.at)
  return `That point is ${reply.sender ?? agent}'s reply${time ? ` at ${time}` : ''}. The original session is not changed.`
}

/**
 * A fork of a session before it starts: the messages it copies, read-only,
 * and a box for what the fork should do. Start fork makes the new session
 * and sends the message; nothing is made before that.
 */
export function ForkDraftPage({ id, at, lists, drafts }: { id: string; at: number; lists: Lists | undefined; drafts: Drafts }) {
  const ports = usePorts()
  const key = forkDraftKey(id, at)
  const draft = useStore(drafts.draft(key))
  const [copied] = useState(() => createResource(async () => {
    const r = await getWholeTranscript(ports, id)
    return r.ok ? { ok: true as const, value: messageRows(id, copiedEntries(r.value, at), key) } : r
  }))
  const view = useStore(copied)
  const rows = view.data ?? []
  const original = lists && findSession(lists, id)
  const agent = agentName(original)
  const [start] = useState(() => createStart({
    create: () => createFork(ports, id, at),
    send: (sessionId, text): Promise<Result<unknown>> => sendMessage(ports, sessionId, text),
  }))
  const state = useStore(start)
  const busy = state.phase === 'creating' || state.phase === 'sending'
  const blank = draft.text.trim() === ''
  const back: Route = { page: 'session', id }

  const open = (sessionId: string, keepText: boolean) => {
    if (keepText) drafts.set(sessionId, draft.text)
    drafts.set(key, '')
    navigate({ page: 'session', id: sessionId })
  }
  const shown = useRef(true)
  useEffect(() => { shown.current = true; return () => { shown.current = false } }, [])
  const leaveIfStarted = (s: StartState) => { if (s.phase === 'started' && shown.current) open(s.sessionId, false) }
  const submit = async (anyway = false) => {
    if (blank) return
    leaveIfStarted(await start.start(draft.text, {}, { anyway }))
  }
  const cancel = () => { drafts.set(key, ''); navigate(back) }

  return (
    <main className="main" aria-label="Fork">
      <div className="page-head">
        <h1 className="t-head clip">Fork of {original ? sessionTitle(original) : 'a session'}</h1>
        <span className="pill">Draft, not started</span>
        {original?.agent && <span className="t-meta nowrap">{original.agent}</span>}
        <a href={format(back)} className="btn btn-sm push" onClick={(e) => { e.preventDefault(); navigate(back) }}>Open the original session</a>
      </div>
      <div className="session-split">
        <div className="session-column">
          <div className="tarea">
            <section className="transcript" aria-label="Copied messages" aria-busy={view.phase === 'loading' || undefined}>
              <div style={ROWS}>
                <div className="notice" role="note" style={{ maxWidth: 720 }}>
                  <span className="warn" style={{ display: 'flex', marginTop: 4 }}><Warn /></span>
                  <div className="grow col-4">
                    <div className="t-label">The earlier messages are copied read-only, up to the point you chose.</div>
                    <div>{pointText(rows, at, agent)}</div>
                  </div>
                </div>
                {view.phase === 'failed' && view.data === undefined ? (
                  <div className="row-12" role="alert">
                    <span className="bad">Could not load the messages to copy. {view.error.message}</span>
                    <button type="button" className="btn btn-sm" onClick={copied.reload}>Try again</button>
                  </div>
                ) : view.phase === 'loading' && view.data === undefined ? (
                  <span className="result is-working" role="status"><span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Loading messages…</span>
                ) : (
                  rows.map((row) =>
                    row.kind === 'message' ? <MessageRow key={row.key} row={row} agent={agent} />
                    : row.kind === 'decision' ? <DecisionRow key={row.key} row={row} />
                    : row.kind === 'preamble' ? <PreambleRow key={row.key} row={row} />
                    : <StepsRow key={row.key} row={row} />,
                  )
                )}
                <div className="row-12" role="separator" aria-label="The fork starts here" style={{ maxWidth: 720 }}>
                  <span className="t-meta nowrap">The fork starts here, with your next message</span>
                  <span className="divider grow" />
                </div>
              </div>
            </section>
          </div>
          <Outcome state={state} onAnyway={() => void submit(true)} onSendAgain={() => void start.sendAgain(draft.text).then(leaveIfStarted)} onOpen={(sid) => open(sid, state.phase === 'not-sent')} />
          <div className="composer">
            <textarea
              rows={1}
              aria-label="First message to the fork"
              placeholder="What should the fork do differently?"
              value={draft.text}
              readOnly={busy}
              onChange={(e) => { drafts.set(key, e.target.value); start.reset() }}
              onKeyDown={(e) => { if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) { e.preventDefault(); void submit() } }}
            />
            <div className="composer-bar">
              <span className="t-meta push">Nothing runs until you start the fork</span>
              <button type="button" className="btn btn-sm" disabled={busy} onClick={cancel}>Cancel</button>
              <button type="button" className="btn btn-sm btn-primary" disabled={blank || busy || (state.phase !== 'idle' && state.phase !== 'refused')} onClick={() => void submit()}>
                {busy && <span className="spin" aria-hidden="true" />}
                {busy ? 'Starting…' : 'Start fork'}
              </button>
            </div>
          </div>
          <div className="statusbar">
            <span>{rows.filter((r) => r.kind === 'message').length} messages copied</span>
            <span className="push">Draft kept in this browser tab until you start or cancel</span>
          </div>
        </div>
      </div>
    </main>
  )
}
