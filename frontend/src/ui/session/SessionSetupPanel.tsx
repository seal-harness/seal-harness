import { useEffect, useState } from 'react'
import { clearSessionAgent, listSessionAgents, setSealFrontMatter, setSessionAgent, setSessionPrompt } from '../../core/api/sessionSetup'
import { createResource } from '../../core/resources/resource'
import { followChanges } from '../../core/settings/live'
import { createEmptySetup } from '../../core/sessions/emptySetup'
import type { SessionInfo } from '../../core/wire/session'
import { usePorts, useStore } from '../bind/core'
import { useLive } from '../bind/live'
import { AgentFileDrop } from './NewSessionPage'

/**
 * Shown on a session that has no messages yet: its agent (a cloned
 * repository's own agents included), a one-off agent file instead, and
 * whether Seal adds its guidance. Each change is saved at once.
 */
export function SessionSetupPanel({ sessionId, session }: { sessionId: string; session: SessionInfo }) {
  const ports = usePorts()
  const live = useLive()
  const [agentsRes] = useState(() => createResource(() => listSessionAgents(ports, sessionId)))
  useEffect(() => followChanges(live, 'agent-defs', agentsRes.reload), [live, agentsRes])
  const agents = useStore(agentsRes).data ?? []
  const [setup] = useState(() => createEmptySetup({
    setAgent: (a) => setSessionAgent(ports, sessionId, a),
    clearAgent: () => clearSessionAgent(ports, sessionId),
    setPrompt: (text, name) => setSessionPrompt(ports, sessionId, text, name),
    setFrontMatter: (on) => setSealFrontMatter(ports, sessionId, on),
  }, { agent: session.agent, agentFile: session.agentFile, frontMatter: session.sealFrontMatter !== false }))
  const s = useStore(setup)
  useEffect(() => setup.seen({ agent: session.agent, agentFile: session.agentFile, frontMatter: session.sealFrontMatter !== false }), [setup, session.agent, session.agentFile, session.sealFrontMatter])
  const def = agents.find((a) => a.isDefault)?.id ?? null
  // A name the list doesn't have (e.g. an agent file's) is still shown as it is.
  const unknown = s.agent !== null && !agents.some((a) => a.id === s.agent) ? s.agent : null

  return (
    <section className="empty-setup col-16" aria-label="Session setup">
      <div className="col-4">
        <span className="t-label">No messages yet.</span>
        <span className="muted">Until the first message, you can still change who answers here and what goes into its prompt.</span>
      </div>
      <label className="field">
        <span className="field-label">Agent</span>
        <select
          className="select"
          aria-label="Agent"
          value={s.file ? '' : s.agent ?? ''}
          disabled={s.file !== null || s.busy}
          onChange={(e) => void setup.chooseAgent(e.target.value === '' ? null : e.target.value)}
        >
          <option value="">{s.file ? 'The agent file' : 'None'}</option>
          {unknown && <option value={unknown}>{unknown}</option>}
          {agents.map((a) => <option key={a.id} value={a.id}>{`${a.displayName ?? a.id}${a.isDefault ? ' (default)' : ''}`}</option>)}
        </select>
      </label>
      <div className="col-4">
        <label className="check">
          <input type="checkbox" checked={s.frontMatter} disabled={s.busy} onChange={(e) => void setup.setFrontMatter(e.target.checked)} />
          Add Seal Harness front matter
        </label>
        <p className="hint">
          {s.frontMatter ? "Seal's guidance and skills are added to the agent's prompt." : "The agent's prompt is used on its own, with nothing added."}
        </p>
      </div>
      <AgentFileDrop
        file={s.file}
        onFile={(f) => void (f ? setup.useFile(f) : setup.removeFile(def ?? agents[0]?.id ?? null))}
        disabled={s.busy}
      />
      {s.error && <p className="t-meta bad" role="status">{s.error}</p>}
    </section>
  )
}
