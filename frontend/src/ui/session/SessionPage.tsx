import { useEffect, useState } from 'react'
import type { Drafts } from '../../core/drafts/drafts'
import { openAsks } from '../../core/sessions/asks'
import { createSessionStatus } from '../../core/sessions/status'
import { openTranscript } from '../../core/transcript/session'
import { findSession, type Lists } from '../../core/wire/session'
import { usePorts, useStore } from '../bind/core'
import { useLive } from '../bind/live'
import { AskCard } from './AskCard'
import { DisconnectedNotice, useConnection } from '../shell/Connection'
import { Composer } from './Composer'
import { PageHead } from './PageHead'
import { Transcript } from './Transcript'

export function SessionPage({ id, lists, drafts }: { id: string; lists: Lists | undefined; drafts: Drafts }) {
  const ports = usePorts()
  const live = useLive()
  const [transcript] = useState(() => openTranscript(ports, id, live))
  const view = useStore(transcript)
  const [asks] = useState(() => openAsks(ports, id, live))
  const open = useStore(asks)
  const [status] = useState(() => createSessionStatus(ports, live, id))
  useEffect(() => status.follow(), [status])
  const state = useStore(status)
  const conn = useConnection()
  const offline = conn.s === 'reconnecting' || conn.s === 'closed'
  const session = lists && findSession(lists, id)
  const agent = session?.agent ?? 'Seal'
  return (
    <main className="main" aria-label="Session">
      <PageHead sessionId={id} session={session} status={state} onStopped={status.stopRequested} />
      <Transcript view={view} agent={agent} onRetry={transcript.retry} />
      {(open.length > 0 || offline) && (
        <div className="dock">
          <DisconnectedNotice />
          {open.map((a) => <AskCard key={a.id} ask={a} agent={agent} onAnswer={(text) => void asks.answer(a.id, text)} />)}
        </div>
      )}
      <Composer sessionId={id} drafts={drafts} label={session?.agent ?? 'the agent'} />
    </main>
  )
}
