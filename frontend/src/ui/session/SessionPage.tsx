import type { Drafts } from '../../core/drafts/drafts'
import { findSession, sessionTitle, type Lists } from '../../core/wire/session'
import { Composer } from './Composer'

export function SessionPage({ id, lists, drafts }: { id: string; lists: Lists | undefined; drafts: Drafts }) {
  const session = lists && findSession(lists, id)
  return (
    <main className="main" aria-label="Session">
      <div className="page-head">
        <h1 className="t-head clip">{session ? sessionTitle(session) : ' '}</h1>
      </div>
      <div style={{ flex: 1 }} />
      <Composer sessionId={id} drafts={drafts} label={session?.agent ?? 'the agent'} />
    </main>
  )
}
