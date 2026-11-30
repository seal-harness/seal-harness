import { findSession, sessionTitle, type Lists } from '../../core/wire/session'

export function SessionPage({ id, lists }: { id: string; lists: Lists | undefined }) {
  const session = lists && findSession(lists, id)
  return (
    <main className="main" aria-label="Session">
      <div className="page-head">
        <h1 className="t-head clip">{session ? sessionTitle(session) : ' '}</h1>
      </div>
    </main>
  )
}
