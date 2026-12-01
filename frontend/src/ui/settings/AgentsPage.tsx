import { useState } from 'react'
import { listAgents, type Agent } from '../../core/api/agents'
import { createItemList } from '../../core/settings/list'
import { createSelection, shown } from '../../core/settings/selection'
import { usePorts, useStore } from '../bind/core'
import { AgentDetails } from './AgentDetails'
import { ItemRow } from './ItemRow'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from './states'
import { useFollowChanges } from './useFollowChanges'

function summary(a: Agent): string {
  return [a.provider, a.model].filter(Boolean).join(' · ')
}

export function AgentsPage() {
  const ports = usePorts()
  const [list] = useState(() => createItemList(() => listAgents(ports), (a: Agent) => a.id))
  useFollowChanges('agent-defs', list)
  const state = useStore(list)
  const [selection] = useState(() => createSelection(ports.tabStore, 'agents'))
  const chosen = useStore(selection)
  const agents = state.data ?? []
  const sel = shown(chosen, agents.map((a) => a.id))
  const open = sel.kind === 'item' ? agents.find((a) => a.id === sel.id) : undefined
  return (
    <>
      <ListColumn title="Agents" noun="Agents" state={{ phase: state.phase, hasData: state.data !== undefined }} count={agents.length}>
        {agents.length === 0 ? (
          <ListEmpty title="No agents yet" text="An agent is a set of instructions, a model and the tools it may use. Agents you define in Seal appear here. Until then, new sessions use Seal without an agent." />
        ) : agents.map((a) => (
          <ItemRow key={a.id} title={a.id} meta={summary(a)} active={a === open} onOpen={() => selection.choose({ kind: 'item', id: a.id })}>
            {a.isDefault ? <span className="pill pill-acc">Default</span> : null}
          </ItemRow>
        ))}
      </ListColumn>
      {open ? <AgentDetails key={open.id} agent={open} />
        : state.data !== undefined ? <EditorEmpty text="Nothing to show yet." />
        : state.phase === 'failed' ? <EditorLoadFailed what="agents" error={state.error} onRetry={list.reload} />
        : <EditorLoading text="Loading agents…" />}
    </>
  )
}
