import { useState } from 'react'
import type { Drafts } from '../../core/drafts/drafts'
import { openTranscript } from '../../core/transcript/session'
import { findSession, sessionTitle, type Lists } from '../../core/wire/session'
import { usePorts, useStore } from '../bind/core'
import { useLive } from '../bind/live'
import { Composer } from './Composer'
import { Transcript } from './Transcript'

export function SessionPage({ id, lists, drafts }: { id: string; lists: Lists | undefined; drafts: Drafts }) {
  const ports = usePorts()
  const live = useLive()
  const [transcript] = useState(() => openTranscript(ports, id, live))
  const view = useStore(transcript)
  const session = lists && findSession(lists, id)
  return (
    <main className="main" aria-label="Session">
      <div className="page-head">
        <h1 className="t-head clip">{session ? sessionTitle(session) : ' '}</h1>
      </div>
      <Transcript view={view} agent={session?.agent ?? 'Seal'} onRetry={transcript.retry} />
      <Composer sessionId={id} drafts={drafts} label={session?.agent ?? 'the agent'} />
    </main>
  )
}
