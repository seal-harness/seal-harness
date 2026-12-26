import { Fragment, useState } from 'react'
import { listTools, type Agent } from '../../core/api/agents'
import { listProviders } from '../../core/api/providers'
import { listProviderModels } from '../../core/api/sessions'
import { createResource } from '../../core/resources/resource'
import { agentTitle, createAgentsPage, groupAgents } from '../../core/settings/agents'
import { shown } from '../../core/settings/selection'
import { modelOptions } from '../../core/sessions/choices'
import { usePorts, useStore } from '../bind/core'
import { AgentEditor } from './AgentEditor'
import type { AgentFacts } from './AgentForm'
import { GroupHeading, useFolded } from './GroupHeading'
import { Plus } from './icons'
import { ItemRow } from './ItemRow'
import { NewAgentEditor } from './NewAgentEditor'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from './states'
import { useFollowChanges } from './useFollowChanges'
import { useLeaveGuard } from './useLeaveGuard'

/** The second line of a row: the id when a display name is shown, then provider and model. */
function summary(a: Agent): string {
  return [agentTitle(a) === a.id ? null : a.id, a.provider, a.model].filter(Boolean).join(' · ')
}

/** Providers, their models and the tools, loaded once when the page opens. */
function useFacts(): AgentFacts {
  const ports = usePorts()
  const [providersRes] = useState(() => createResource(() => listProviders(ports)))
  const [modelsRes] = useState(() => createResource(() => listProviderModels(ports)))
  const [toolsRes] = useState(() => createResource(() => listTools(ports)))
  const providers = useStore(providersRes).data ?? []
  const models = modelOptions(useStore(modelsRes).data ?? [], providers)
  return { providers, models, tools: useStore(toolsRes).data ?? null }
}

export function AgentsPage() {
  const ports = usePorts()
  const [page] = useState(() => createAgentsPage(ports))
  useFollowChanges('agent-defs', page.list)
  const state = useStore(page.list)
  const chosen = useStore(page.selection)
  const drafts = useStore(page.drafts)
  const newDraft = useStore(page.newDrafts).items.form
  useLeaveGuard(Object.keys(drafts.items).length > 0 || newDraft !== undefined)
  const facts = useFacts()
  const groups = useFolded()
  const agents = state.data ?? []
  const sel = shown(chosen, agents.map((a) => a.id))
  const open = sel.kind === 'item' ? agents.find((a) => a.id === sel.id) : undefined
  const startNew = () => page.selection.choose({ kind: 'new' })
  const make = <button type="button" className="btn btn-sm push" onClick={startNew}><Plus />New agent</button>
  return (
    <>
      <ListColumn title="Agents" noun="Agents" state={{ phase: state.phase, hasData: state.data !== undefined }} count={agents.length} action={make}>
        {sel.kind === 'new' ? (
          <ItemRow title="New agent" meta="Fill in the form" active onOpen={startNew}><span className="unsaved push">Not created</span></ItemRow>
        ) : null}
        {agents.length === 0 ? (
          <ListEmpty title="No agents yet" text="An agent is a set of instructions, a model and the tools it may use. Agents you create appear here. Until then, new sessions use Seal without an agent.">
            {sel.kind === 'new' ? null : <button type="button" className="btn btn-primary" onClick={startNew}><Plus />Create an agent</button>}
          </ListEmpty>
        ) : groupAgents(agents).map((g) => {
          const label = g.label
          return (
            <Fragment key={label ?? ''}>
              {label ? <GroupHeading label={label} count={g.agents.length} open={!groups.folded(label)} onToggle={() => groups.toggle(label)} /> : null}
              {label && groups.folded(label) ? null : g.agents.map((a) => (
                <ItemRow key={a.id} title={agentTitle(a)} meta={summary(a)} active={a === open} onOpen={() => page.selection.choose({ kind: 'item', id: a.id })}>
                  {a.isDefault ? <span className="pill pill-acc">Default</span> : null}
                  {drafts.items[a.id] ? <span className="unsaved push">Unsaved</span> : null}
                </ItemRow>
              ))}
            </Fragment>
          )
        })}
      </ListColumn>
      {sel.kind === 'new' && state.data !== undefined ? <NewAgentEditor page={page} facts={facts} />
        : open ? <AgentEditor key={open.id} agent={open} page={page} facts={facts} />
        : state.data !== undefined ? <EditorEmpty text="Nothing to edit yet. A new agent opens here." />
        : state.phase === 'failed' ? <EditorLoadFailed what="agents" error={state.error} onRetry={page.list.reload} />
        : <EditorLoading text="Loading agents…" />}
    </>
  )
}
