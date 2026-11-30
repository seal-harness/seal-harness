import { useState } from 'react'
import { getLists } from '../../core/api/sessions'
import { createResource } from '../../core/resources/resource'
import { findSession, sessionTitle } from '../../core/wire/session'
import { usePorts, useStore } from '../bind/core'

export function SessionPage({ id }: { id: string }) {
  const ports = usePorts()
  const [lists] = useState(() => createResource(() => getLists(ports)))
  const state = useStore(lists)
  const session = state.data && findSession(state.data, id)
  return (
    <main className="main" aria-label="Session">
      <div className="page-head">
        <h1 className="t-head clip">{session ? sessionTitle(session) : ' '}</h1>
      </div>
    </main>
  )
}
