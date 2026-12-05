import { useEffect, useId, useRef, useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { getContextWindow, sendMessage, setArchived } from '../../core/api/sessions'
import type { Drafts } from '../../core/drafts/drafts'
import { boxHasDraft, putBack } from '../../core/drafts/sendAgain'
import type { Route } from '../../core/routes'
import { createArchive } from '../../core/sessions/archive'
import { agentName, providerName } from '../../core/sessions/agentName'
import { openAsks, type OpenAsk } from '../../core/sessions/asks'
import { createCommandOutputs, replyEffect, type SendReply } from '../../core/sessions/commands'
import { followCurrentTool } from '../../core/sessions/currentTool'
import { modelCommand } from '../../core/sessions/model'
import { followOrphan } from '../../core/sessions/orphan'
import { createResource } from '../../core/resources/resource'
import { isArchived, markListed } from '../../core/sessions/list'
import { sessionTab } from '../../core/harness/tabs'
import { sendBlock, waitsForTurn } from '../../core/sessions/sending'
import { createSessionStatus } from '../../core/sessions/status'
import { readingPlace } from '../../core/scroll/position'
import { lastSeenFor } from '../../core/sessions/lastSeen'
import { createViewMode, followViewMode } from '../../core/transcript/view'
import type { openTranscript } from '../../core/transcript/session'
import { findSession, type Lists } from '../../core/wire/session'
import { usePorts, useStore } from '../bind/core'
import { useFeature, useLive } from '../bind/live'
import { navigate } from '../shell/router'
import { ArchivedNotice } from './ArchivedNotice'
import { AskCard } from './AskCard'
import { useTray } from './Attachments'
import { CommandOutputs } from './CommandOutputs'
import { Composer } from './Composer'
import type { Continue, SendAgain } from './FailureRow'
import { FilesPanel } from './FilesPanel'
import { ModelPicker } from './ModelPicker'
import { OfflineNotice, ShownAsOf, useOfflineSince } from './OfflineNotice'
import { PageHead } from './PageHead'
import { SessionSetupPanel } from './SessionSetupPanel'
import { StatusBar, WorkingLine } from './StatusBar'
import { Transcript } from './Transcript'
import { ViewControl } from './ViewControl'

export function SessionPage({ id, lists, drafts, transcripts }: {
  id: string; lists: Lists | undefined; drafts: Drafts
  /** Where the transcript comes from: the same one again when the session was opened recently. */
  transcripts: { open(id: string): ReturnType<typeof openTranscript> }
}) {
  const ports = usePorts()
  const live = useLive()
  const [transcript] = useState(() => transcripts.open(id))
  // Readable or Everything, remembered in this browser and shared with its tabs.
  const [view] = useState(() => createViewMode(ports.sharedStore))
  const mode = useStore(view)
  useEffect(() => followViewMode(ports.sharedStore, view.set), [ports, view])
  // Taken by Transcript; the control calls it before the view changes, while the
  // rows it measures are still on the page.
  const captureRef = useRef<(() => void) | null>(null)
  const [place] = useState(() => readingPlace(ports.tabStore, id))
  const [seen] = useState(() => {
    const record = lastSeenFor(ports.sharedStore)
    return { before: record.lastSeen(id), mark: (entry: string) => record.markSeen(id, entry) }
  })
  const [asks] = useState(() => openAsks(ports, id, live))
  const open = useStore(asks)
  const [status] = useState(() => createSessionStatus(ports, live, id))
  useEffect(() => status.follow(), [status])
  const state = useStore(status)
  const offlineSince = useOfflineSince()
  const session = lists && findSession(lists, id)
  const agent = agentName(session)
  const [filesOpen, setFilesOpen] = useState(false)
  const filesId = useId()
  const filesButton = useRef<HTMLButtonElement>(null)
  const [archive] = useState(() => createArchive((to) => setArchived(ports, id, to)))
  const archiveState = useStore(archive)
  const listedArchived = lists ? isArchived(lists, id) : false
  useEffect(() => archive.listed(listedArchived), [archive, listedArchived])
  const archived = archive.shown(listedArchived)
  const tray = useTray(id)
  const box = useRef<HTMLTextAreaElement>(null)
  const [sendAgain] = useState<SendAgain>(() => {
    const target = { sessionId: id, drafts, tray }
    return {
      hasDraft: () => boxHasDraft(target),
      put: (message) => {
        const missing = putBack(ports, target, message)
        box.current?.focus()
        return missing
      },
    }
  })
  const canFork = useFeature('fork')
  const [fork] = useState(() => (at: number): Route => ({ page: 'fork', id, at }))
  // What commands answered: shown here only, never saved; a command that started a session opens it.
  const [outputs] = useState(() => createCommandOutputs())
  const shownOutputs = useStore(outputs)
  const [onReply] = useState(() => (sent: string, reply: SendReply) => {
    const fx = replyEffect(sent, reply)
    if (fx.output) outputs.add(fx.output)
    if (fx.open && fx.open !== id) navigate({ page: 'session', id: fx.open })
  })
  const [tool] = useState(() => followCurrentTool(live, id))
  useEffect(() => tool.follow(), [tool])
  const runningTool = useStore(tool)
  // A question asked before Seal restarted is gone from the gateway; it is answered with a plain message.
  const [orphans] = useState(() => followOrphan(transcript))
  const orphan = useStore(orphans)
  const [orphanAnswer] = useState(() => createAction(async (text: string) => {
    const r = await sendMessage(ports, id, text)
    if (r.ok) onReply(text, r.value)
    return r
  }))
  const orphanState = useStore(orphanAnswer)
  // A failed turn's Continue: the word "continue", sent like a message from the box.
  const [cont] = useState<Continue>(() => {
    const action = createAction(async () => {
      const r = await sendMessage(ports, id, 'continue')
      if (r.ok) onReply('continue', r.value)
      return r
    })
    return { send: () => action.start(undefined) }
  })
  const provider = providerName(session)
  const model = session?.model ?? null
  const [contextWindow, setContextWindow] = useState<{ key: string; window: number | null } | null>(null)
  const modelKey = provider && model ? `${provider}/${model}` : null
  useEffect(() => {
    if (!provider || !model) return
    const key = `${provider}/${model}`
    const r = createResource(() => getContextWindow(ports, provider, model))
    return r.subscribe(() => { const v = r.get(); if (v.phase !== 'loading') setContextWindow({ key, window: v.data ?? null }) })
  }, [ports, provider, model])
  const [changeModel] = useState(() => createAction(async (m: { provider: string; model: string }) => {
    const text = modelCommand(m.provider, m.model)
    if (text === null) return { ok: true as const, value: null }
    const r = await sendMessage(ports, id, text)
    if (r.ok) onReply(text, r.value)
    return r
  }))
  const changing = useStore(changeModel)
  // Arriving at a session puts the cursor in its message box.
  useEffect(() => { box.current?.focus({ preventScroll: true }) }, [])
  const blocked = sendBlock(state, open.length, offlineSince === null)
  const running = waitsForTurn(state)
  const showOrphan = orphan !== null && open.length === 0 && state.waiting === 0 && !running && !archived
  const orphanAsk: OpenAsk | null = orphan && {
    id: orphan.id, question: orphan.question, options: orphan.options, approval: null,
    state: orphanState.phase === 'pending' ? { phase: 'sending', answer: '' }
      : orphanState.phase === 'failed' || orphanState.phase === 'refused' || orphanState.phase === 'unknown' ? { phase: orphanState.phase === 'unknown' ? 'unknown' : 'failed', message: orphanState.error.message }
      : { phase: 'idle' },
  }
  // A session with no messages can still be set up, until a turn starts. The list says when it has some,
  // so a transcript that is still loading never shows the setup for a moment.
  const idle = state.state.s !== 'working' && state.state.s !== 'stopping'
  const noMessages = session !== undefined && !session.firstMessageSnippet && !session.lastEntryId
  const setup = !archived && session && noMessages && idle ? <SessionSetupPanel key={id} sessionId={id} session={session} /> : undefined
  return (
    <main className="main" aria-label="Session">
      <PageHead
        className="session-head"
        view={<ViewControl mode={mode} onChange={view.set} beforeChange={() => captureRef.current?.()} />}
        sessionId={id}
        session={session}
        original={lists && session?.branchedFrom ? findSession(lists, session.branchedFrom) : undefined}
        status={lists ? markListed(state, lists, id) : state}
        offlineSince={offlineSince}
        onStopped={status.stopRequested}
        files={{ open: filesOpen, panelId: filesId, buttonRef: filesButton, toggle: () => setFilesOpen((o) => !o) }}
        archive={{ archived, state: archiveState, archive: () => void archive.set(true) }}
        tab={lists ? sessionTab(lists, id) : undefined}
      />
      {archived && <ArchivedNotice state={archiveState} onRestore={() => void archive.set(false)} />}
      <div className="session-split">
        <div className="session-column">
          <Transcript transcript={transcript} agent={agent} density={mode} captureRef={captureRef} onChangeDensity={view.set} place={place} seen={seen} sendAgain={archived ? null : sendAgain} cont={archived || blocked !== null ? null : cont} onFork={canFork ? fork : undefined} empty={setup} />
          {offlineSince ? <ShownAsOf since={offlineSince} agent={agent} /> : <WorkingLine agent={agent} status={state} tool={runningTool} />}
          {(open.length > 0 || offlineSince || shownOutputs.length > 0 || showOrphan) && (
            <div className="dock">
              {offlineSince && <OfflineNotice since={offlineSince} />}
              <CommandOutputs outputs={shownOutputs} onDismiss={outputs.dismiss} />
              {open.map((a) => (
                <AskCard
                  key={a.id}
                  ask={a}
                  agent={agent}
                  onAnswer={(text) => void asks.answer(a.id, text)}
                  onDecide={(scope) => void asks.decide(a.id, scope)}
                  onCancel={a.approval ? undefined : () => void asks.cancel(a.id)}
                />
              ))}
              {showOrphan && orphanAsk && (
                <AskCard
                  ask={orphanAsk}
                  agent={agent}
                  onAnswer={(text) => void orphanAnswer.start(text)}
                  onDecide={() => {}}
                  hint="Seal restarted while this question was open. Your answer goes as a message, and the agent goes on from there."
                />
              )}
            </div>
          )}
          <Composer
            sessionId={id}
            drafts={drafts}
            tray={tray}
            box={box}
            label={agent}
            provider={provider}
            readOnly={archived}
            blocked={blocked}
            turnRunning={running}
            onReply={onReply}
            extra={!archived && provider && model ? (
              <ModelPicker
                current={{ provider, model }}
                disabled={changing.phase === 'pending' || running || blocked !== null}
                title={running ? 'The model can be changed once the turn has ended' : 'The model for the next turns of this session'}
                onPick={(m) => void changeModel.start(m)}
              />
            ) : null}
          />
          <StatusBar
            status={state}
            offlineSince={offlineSince}
            tokensTotal={session?.tokensTotal ?? null}
            context={session?.tokensUsed != null ? { used: session.tokensUsed, window: contextWindow?.key === modelKey ? contextWindow.window : null } : null}
            createdAt={session?.createdAt ?? null}
          />
        </div>
        {filesOpen ? <FilesPanel sessionId={id} id={filesId} onClose={() => { setFilesOpen(false); filesButton.current?.focus() }} /> : null}
      </div>
    </main>
  )
}
