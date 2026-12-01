import { useEffect, useId, useRef, useState } from 'react'
import { setArchived } from '../../core/api/sessions'
import type { Drafts } from '../../core/drafts/drafts'
import { boxHasDraft, putBack } from '../../core/drafts/sendAgain'
import { createArchive } from '../../core/sessions/archive'
import { agentName, providerName } from '../../core/sessions/agentName'
import { openAsks } from '../../core/sessions/asks'
import { isArchived, markFailed } from '../../core/sessions/list'
import { sendBlock } from '../../core/sessions/sending'
import { createSessionStatus } from '../../core/sessions/status'
import { readingPlace } from '../../core/scroll/position'
import { lastSeenFor } from '../../core/sessions/lastSeen'
import type { openTranscript } from '../../core/transcript/session'
import { findSession, type Lists } from '../../core/wire/session'
import { usePorts, useStore } from '../bind/core'
import { useFeature, useLive } from '../bind/live'
import { navigate } from '../shell/router'
import { ArchivedNotice } from './ArchivedNotice'
import { AskCard } from './AskCard'
import { useTray } from './Attachments'
import { Composer } from './Composer'
import type { SendAgain } from './FailureRow'
import { FilesPanel } from './FilesPanel'
import { OfflineNotice, ShownAsOf, useOfflineSince } from './OfflineNotice'
import { PageHead } from './PageHead'
import { SessionSetupPanel } from './SessionSetupPanel'
import { StatusBar, WorkingLine } from './StatusBar'
import { Transcript } from './Transcript'

export function SessionPage({ id, lists, drafts, transcripts }: {
  id: string; lists: Lists | undefined; drafts: Drafts
  /** Where the transcript comes from: the same one again when the session was opened recently. */
  transcripts: { open(id: string): ReturnType<typeof openTranscript> }
}) {
  const ports = usePorts()
  const live = useLive()
  const [transcript] = useState(() => transcripts.open(id))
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
  const [fork] = useState(() => (at: number) => navigate({ page: 'fork', id, at }))
  // A session with no messages can still be set up, until a turn starts. The list says when it has some,
  // so a transcript that is still loading never shows the setup for a moment.
  const idle = state.state.s !== 'working' && state.state.s !== 'stopping'
  const noMessages = session !== undefined && !session.firstMessageSnippet && !session.lastEntryId
  const setup = !archived && session && noMessages && idle ? <SessionSetupPanel key={id} sessionId={id} session={session} /> : undefined
  return (
    <main className="main" aria-label="Session">
      <PageHead
        sessionId={id}
        session={session}
        original={lists && session?.branchedFrom ? findSession(lists, session.branchedFrom) : undefined}
        status={lists ? markFailed(state, lists, id) : state}
        offlineSince={offlineSince}
        onStopped={status.stopRequested}
        files={{ open: filesOpen, panelId: filesId, buttonRef: filesButton, toggle: () => setFilesOpen((o) => !o) }}
        archive={{ archived, state: archiveState, archive: () => void archive.set(true) }}
      />
      {archived && <ArchivedNotice state={archiveState} onRestore={() => void archive.set(false)} />}
      <div className="session-split">
        <div className="session-column">
          <Transcript transcript={transcript} agent={agent} place={place} seen={seen} sendAgain={archived ? null : sendAgain} onFork={canFork ? fork : undefined} empty={setup} />
          {offlineSince ? <ShownAsOf since={offlineSince} agent={agent} /> : <WorkingLine agent={agent} status={state} />}
          {(open.length > 0 || offlineSince) && (
            <div className="dock">
              {offlineSince && <OfflineNotice since={offlineSince} />}
              {open.map((a) => <AskCard key={a.id} ask={a} agent={agent} onAnswer={(text) => void asks.answer(a.id, text)} onDecide={(scope) => void asks.decide(a.id, scope)} />)}
            </div>
          )}
          <Composer sessionId={id} drafts={drafts} tray={tray} box={box} label={agent} provider={providerName(session)} readOnly={archived} blocked={sendBlock(state, open.length, offlineSince === null)} />
          <StatusBar status={state} offlineSince={offlineSince} tokensTotal={session?.tokensTotal ?? null} />
        </div>
        {filesOpen ? <FilesPanel sessionId={id} id={filesId} onClose={() => { setFilesOpen(false); filesButton.current?.focus() }} /> : null}
      </div>
    </main>
  )
}
