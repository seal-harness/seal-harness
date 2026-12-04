import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { agentProblem, type AgentsPage } from '../../core/settings/agents'
import { usePorts, useStore } from '../bind/core'
import { AgentForm, type AgentFacts } from './AgentForm'
import { SaveFailed, SaveStatus } from './results'
import { BackToList } from './steps'

export function NewAgentEditor({ page, facts }: { page: AgentsPage; facts: AgentFacts }) {
  const ports = usePorts()
  useStore(page.newDrafts)
  const list = useStore(page.list)
  const f = page.newForm()
  const problem = agentProblem(f, list.data ?? [], null)
  const [at, setAt] = useState(0)
  const [create] = useState(() => createAction(async () => {
    const r = await page.create()
    setAt(ports.clock.now())
    return r
  }))
  const state = useStore(create)
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">New agent</h2>
        <span className="t-meta">Nothing is created until you press Create agent</span>
      </div>
      <div className="editor-body">
        <AgentForm id="na" f={f} onChange={page.editNew} facts={facts} renames={false} />
      </div>
      <SaveFailed state={state} at={at} title="The agent was not created" />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {state.phase === 'pending' || state.phase === 'unknown' ? <SaveStatus state={state} at={at} what="the agent" />
            : problem ? <span className="hint" id="naWhy">{problem}</span>
            : <span className="hint">Kept in this browser tab until you create it or cancel.</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={problem !== null || state.phase === 'pending'} aria-describedby={problem ? 'naWhy' : undefined} onClick={() => void create.start(undefined)}>Create agent</button>
        <button type="button" className="btn" onClick={page.cancelNew}>Cancel</button>
      </div>
    </div>
  )
}
