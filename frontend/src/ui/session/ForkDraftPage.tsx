import { useEffect, useLayoutEffect, useRef, useState } from 'react'
import type { Result } from '../../core/api/client'
import { createFork, sendMessage } from '../../core/api/sessions'
import type { Drafts } from '../../core/drafts/drafts'
import { createResource } from '../../core/resources/resource'
import type { Route } from '../../core/routes'
import { agentName, providerName } from '../../core/sessions/agentName'
import type { ModelOption } from '../../core/sessions/choices'
import { modelCommand } from '../../core/sessions/model'
import { copiedEntries } from '../../core/sessions/fork'
import { createStart, type StartState } from '../../core/sessions/start'
import { getWholeTranscript } from '../../core/transcript/load'
import { clockTime, messageRows, type TranscriptRow } from '../../core/transcript/messages'
import { findSession, sessionTitle, type Lists } from '../../core/wire/session'
import { usePorts, useStore } from '../bind/core'
import { AppLink } from '../kit/AppLink'
import { navigate } from '../shell/router'
import { DecisionRow } from './DecisionRow'
import { MessageRow } from './MessageRow'
import { ModelPicker } from './ModelPicker'
import { Outcome } from './NewSessionPage'
import { PreambleRow } from './PreambleRow'
import { StepsRow } from './StepsRow'

const ROWS = { display: 'flex', flexDirection: 'column', gap: 20 } as const

/** The draft's key beside the sessions' own drafts. */
export const forkDraftKey = (id: string, at: number) => `fork:${id}:${at}`

/** Where the fork starts: the last copied message or step at that point, said plainly. */
function pointText(rows: readonly TranscriptRow[], at: number, agent: string): string {
  const same = 'The original session is not changed.'
  const row = [...rows].reverse().find((r) => (r.kind === 'steps' ? r.steps.some((s) => s.forkAt === at) : r.forkAt === at))
  if (!row) return same
  if (row.kind === 'steps') {
    const step = [...row.steps].reverse().find((s) => s.forkAt === at)
    return `That point is the step ${step?.name ?? ''}${timeText(row.at)}. ${same}`
  }
  if (row.kind === 'message') {
    const what = row.from === 'you' ? 'your message' : row.from === 'agent' ? `${row.sender ?? agent}'s reply` : 'the failed turn'
    return `That point is ${what}${timeText(row.at)}. ${same}`
  }
  return `That point is ${row.kind === 'preamble' ? row.title : 'the answer'}${timeText(row.at)}. ${same}`
}

const timeText = (at: string) => {
  const time = clockTime(at)
  return time ? ` at ${time}` : ''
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
  const busy = state.phase === 'creating' || state.phase === 'preparing' || state.phase === 'sending'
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
  /**
   * A fork takes its message out of the box at once (see NewSessionPage), so
   * leaving while it starts cannot leave the text behind; one that turns out
   * not to have taken it puts it back.
   */
  const finish = (s: StartState, sent: string) => {
    if (s.phase !== 'started') drafts.restore(key, sent)
    leaveIfStarted(s)
  }
  // The fork keeps the original's model unless another is chosen; it is changed before the first message.
  const originalProvider = providerName(original)
  const originalModel: ModelOption | null = originalProvider && original ? { provider: originalProvider, model: original.model } : null
  const [model, setModel] = useState<ModelOption | null>(null)
  const chosen = model ?? originalModel
  const switchTo = model && originalModel && (model.provider !== originalModel.provider || model.model !== originalModel.model) ? modelCommand(model.provider, model.model) : null
  const submit = async (anyway = false) => {
    if (blank) return
    const prepare = switchTo ? (sessionId: string) => sendMessage(ports, sessionId, switchTo) : undefined
    const sent = draft.text
    drafts.set(key, '')
    finish(await start.start(sent, {}, { anyway, prepare }), sent)
  }
  /** Send the message that is still here again, to the session that was already made. */
  const retry = async (send: (message: string) => Promise<StartState>) => {
    const message = draft.text
    drafts.set(key, '')
    finish(await send(message), message)
  }
  // Opens at the end, where the fork starts, and stays there while rows take their size, until the reader scrolls.
  const box = useRef<HTMLElement>(null)
  const loaded = view.data !== undefined
  useLayoutEffect(() => {
    const el = box.current
    if (!el || !loaded) return
    let atEnd = true
    const toEnd = () => { if (atEnd) el.scrollTop = el.scrollHeight }
    const read = () => { atEnd = el.scrollHeight - el.clientHeight - el.scrollTop < 2 }
    toEnd()
    const sizes = new ResizeObserver(toEnd)
    sizes.observe(el)
    if (el.firstElementChild) sizes.observe(el.firstElementChild)
    el.addEventListener('scroll', read)
    return () => { sizes.disconnect(); el.removeEventListener('scroll', read) }
  }, [loaded])
  const cancel = () => { drafts.set(key, ''); navigate(back) }

  return (
    <main className="main" aria-label="Fork">
      <div className="page-head">
        <h1 className="t-head clip">Fork of {original ? sessionTitle(original) : 'a session'}</h1>
        <span className="pill">Draft, not started</span>
        {original?.agent && <span className="t-meta nowrap">{original.agent}</span>}
        <AppLink to={back} className="btn btn-sm push">Open the original session</AppLink>
      </div>
      <div className="session-split">
        <div className="session-column">
          <div className="tarea">
            <section ref={box} className="transcript" aria-label="Copied messages" aria-busy={view.phase === 'loading' || undefined}>
              <div style={ROWS}>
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
                <div className="t-meta col-4" role="note" style={{ maxWidth: 720 }}>
                  <div>The earlier messages are copied read-only, up to the point you chose. {pointText(rows, at, agent)}</div>
                  {original?.machine && <div>Runs on <span className="mono">{original.machine}</span>, like the original.</div>}
                </div>
              </div>
            </section>
          </div>
          <Outcome state={state} onAnyway={() => void submit(true)} onSendAgain={() => void retry((message) => start.sendAgain(message))} onSendAnyway={() => void retry((message) => start.sendAnyway(message))} onOpen={(sid) => open(sid, state.phase === 'not-sent' || state.phase === 'not-prepared')} />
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
              <ModelPicker current={chosen} disabled={busy} title="The model the fork uses" onPick={setModel} />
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
