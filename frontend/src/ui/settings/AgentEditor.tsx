import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Agent } from '../../core/api/agents'
import { agentProblem, agentTitle, fieldsOf, type AgentsPage } from '../../core/settings/agents'
import { usePorts, useStore } from '../bind/core'
import { AgentForm, type AgentFacts } from './AgentForm'
import { ChooseVersion } from './ChangedElsewhere'
import { ConfirmDialog } from './ConfirmDialog'
import { ConflictNotice } from './ConflictNotice'
import { Warn } from './icons'
import { SaveFailed, SaveStatus } from './results'
import { BackToList } from './steps'

const toolsText = (t: Agent['tools'] | string[]) => (t === 'all' ? 'All tools' : t.join('\n'))

/**
 * "Use this agent for new sessions" is its own action with its own result,
 * never part of Save. Unticking it leaves new sessions without an agent.
 */
function DefaultAgentToggle({ agent, page }: { agent: Agent; page: AgentsPage }) {
  const [make] = useState(() => createAction((on: boolean) => page.setDefault(on ? agent.id : null)))
  const state = useStore(make)
  return (
    <div className="col-4">
      <label className="check">
        <input type="checkbox" checked={agent.isDefault} disabled={state.phase === 'pending'} aria-describedby="agDefHint"
          onChange={(e) => void make.start(e.target.checked)} />
        Use this agent for new sessions
      </label>
      <span className="hint" id="agDefHint" role="status">
        {state.phase === 'pending' ? 'Changing…'
          : state.phase === 'refused' || state.phase === 'failed' ? `Not changed: ${state.error.message}`
          : state.phase === 'unknown' ? 'No answer from Seal, so it is not known whether this changed. The list was loaded again.'
          : agent.isDefault ? 'New sessions use this agent unless another one is chosen for them.'
          : 'New sessions use this agent only when it is chosen for them.'}
      </span>
    </div>
  )
}

export function AgentEditor({ agent, page, facts }: { agent: Agent; page: AgentsPage; facts: AgentFacts }) {
  const ports = usePorts()
  const drafts = useStore(page.drafts)
  const list = useStore(page.list)
  const draft = drafts.items[agent.id]
  const fields = draft ?? fieldsOf(agent)
  const [at, setAt] = useState(0)
  const [save] = useState(() => createAction(async () => {
    const r = await page.save(agent.id)
    setAt(ports.clock.now())
    return r
  }))
  const saving = useStore(save)
  const [asking, setAsking] = useState(false)
  const [remove] = useState(() => createAction(async () => {
    const r = await page.remove(agent.id)
    setAt(ports.clock.now())
    setAsking(false)
    return r
  }))
  const removing = useStore(remove)
  const drift = page.drift(agent)
  const problem = draft ? agentProblem(draft, list.data ?? [], agent) : null
  const quiet = saving.phase === 'idle' || (saving.phase === 'done' && draft !== undefined)
  const saved = fieldsOf(agent)
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">{agentTitle(agent)}</h2>
        {agent.isDefault ? <span className="pill pill-acc">Default</span> : null}
        {agent.group ? <span className="pill">{agent.group}</span> : null}
        {draft ? <span className="unsaved">Unsaved</span> : null}
      </div>
      <div className="editor-body">
        <AgentForm id="ag" f={fields} onChange={(f) => page.edit(agent, f)} facts={facts} renames savedGroup={agent.group} />
        <div className="editor-form">
          <DefaultAgentToggle agent={agent} page={page} />
        </div>
      </div>
      {drift === 'changed' && draft ? (
        <ConflictNotice
          what="agent"
          rows={[
            { label: 'Name', mine: draft.name, saved: saved.name },
            { label: 'Group', mine: draft.group, saved: saved.group },
            { label: 'Display name', mine: draft.displayName, saved: saved.displayName },
            { label: 'Provider', mine: draft.provider, saved: saved.provider },
            { label: 'Model', mine: draft.model, saved: saved.model },
            { label: 'Instructions', mine: draft.instructions, saved: saved.instructions },
            { label: 'Allowed tools', mine: toolsText(draft.tools), saved: toolsText(saved.tools) },
          ]}
          onKeepMine={() => page.keepMine(agent)}
          onLoadSaved={() => page.revert(agent.id)}
        />
      ) : null}
      {draft ? <SaveFailed state={saving} at={at} /> : null}
      <SaveFailed state={removing} at={at} title="The agent was not deleted" edited={draft !== undefined} revert={draft !== undefined} again="press Delete agent again" />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {drift === 'changed' ? <ChooseVersion />
            : !quiet && saving.phase !== 'refused' && saving.phase !== 'failed' ? <SaveStatus state={saving} at={at} what="the agent" />
            : drift === 'unknown' ? <span className="row warn"><Warn /><span>Seal can't tell whether this agent was changed elsewhere since you started editing. Saving replaces what is stored.</span></span>
            : problem ? <span className="hint" id="agWhy">{problem}</span>
            : draft ? (
              <span className="unsaved">{drafts.kept ? 'Edited, not saved yet. Kept in this browser tab if you leave the page.' : 'Edited, not saved yet. This browser would not keep it, so it is lost if you leave the page.'}</span>
            ) : null}
        </div>
        <button type="button" className="btn btn-primary" disabled={!draft || problem !== null || drift === 'changed' || saving.phase === 'pending'}
          aria-describedby={problem ? 'agWhy' : undefined} onClick={() => void save.start(undefined)}>Save changes</button>
        {draft ? <button type="button" className="btn" onClick={() => page.revert(agent.id)}>Revert</button> : null}
        <button type="button" className="btn btn-danger push" onClick={() => setAsking(true)}>Delete agent</button>
      </div>
      {asking ? (
        <ConfirmDialog
          title={<>Delete <span className="mono">{agent.id}</span>?</>}
          confirm="Delete agent"
          busy={removing.phase === 'pending'}
          onConfirm={() => void remove.start(undefined)}
          onCancel={() => setAsking(false)}
        >
          <p className="muted">This removes the agent from Seal. Sessions and schedules that use it can no longer start with it. This cannot be undone.</p>
          {agent.isDefault ? <p className="muted">It is the agent new sessions use, so they then start without one.</p> : null}
          {draft ? <p className="muted">Your unsaved edits to this agent are dropped too.</p> : null}
        </ConfirmDialog>
      ) : null}
    </div>
  )
}
