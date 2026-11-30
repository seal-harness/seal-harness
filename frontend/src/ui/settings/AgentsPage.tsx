import { useState } from 'react'
import { listAgents, type Agent } from '../../core/api/agents'
import { createItemList } from '../../core/settings/list'
import { usePorts, useStore } from '../bind/core'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from './states'

function summary(a: Agent): string {
  return [a.provider, a.model].filter(Boolean).join(' · ')
}

export function AgentsPage() {
  const ports = usePorts()
  const [list] = useState(() => createItemList(() => listAgents(ports), (a: Agent) => a.id))
  const state = useStore(list)
  const agents = state.data ?? []
  return (
    <>
      <ListColumn title="Agents" noun="Agents" state={{ phase: state.phase, hasData: state.data !== undefined }} count={agents.length}>
        {agents.length === 0 ? (
          <ListEmpty title="No agents yet" text="An agent is a set of instructions, a model and the tools it may use. Agents you define in Seal appear here." />
        ) : agents.map((a) => (
          <button key={a.id} type="button" className="lrow">
            <span className="row"><span className="t-label clip">{a.id}</span>{a.isDefault ? <span className="pill pill-acc">Default</span> : null}</span>
            <span className="t-meta clip-2">{summary(a)}</span>
          </button>
        ))}
      </ListColumn>
      {state.data !== undefined ? <EditorEmpty text={agents.length === 0 ? 'Nothing to show yet.' : ''} />
        : state.phase === 'failed' ? <EditorLoadFailed what="agents" error={state.error} onRetry={list.reload} />
        : <EditorLoading text="Loading agents…" />}
    </>
  )
}
