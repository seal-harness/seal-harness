import { useEffect, useState } from 'react'
import { listTools, type Agent } from '../../core/api/agents'
import { usePorts } from '../bind/core'
import { Warn } from './icons'
import { BackToList } from './steps'

const TAG = { paddingRight: 12 }
const val = (v: string | null) => v ?? ''

/**
 * The allowed tools that aren't in Seal's own list, or null while the list
 * isn't known (not asked for, not answered, or an agent allowed every tool).
 */
function useUnknownTools(tools: Agent['tools']): string[] | null {
  const ports = usePorts()
  const [known, setKnown] = useState<string[] | null>(null)
  const named = tools !== 'all' && tools.length > 0
  useEffect(() => {
    if (!named) return
    let live = true
    void listTools(ports).then((r) => { if (live && r.ok) setKnown(r.value) })
    return () => { live = false }
  }, [ports, named])
  if (!named || known === null) return null
  return tools.filter((t) => !known.includes(t))
}

/** One agent, read only. Allowed tools that Seal doesn't have are marked. */
export function AgentDetails({ agent }: { agent: Agent }) {
  const unknown = useUnknownTools(agent.tools)
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">{agent.id}</h2>
        {agent.isDefault ? <span className="pill pill-acc">Default</span> : null}
        {agent.group ? <span className="pill">{agent.group}</span> : null}
        <span className="t-meta">Read only</span>
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="row-16">
            <div className="field grow"><label htmlFor="agName">Name</label><input id="agName" className="input" type="text" value={agent.id} readOnly /></div>
            <div className="field grow"><label htmlFor="agShown">Display name</label><input id="agShown" className="input" type="text" value={val(agent.displayName)} readOnly /></div>
          </div>
          <div className="row-16">
            <div className="field grow"><label htmlFor="agProv">Provider</label><input id="agProv" className="input" type="text" value={val(agent.provider)} readOnly /></div>
            <div className="field grow"><label htmlFor="agModel">Model</label><input id="agModel" className="input" type="text" value={val(agent.model)} readOnly /></div>
          </div>
          <div className="field"><label htmlFor="agPrompt">Instructions</label><textarea id="agPrompt" className="textarea" rows={8} value={val(agent.instructions)} readOnly /></div>
          <div className="field">
            <span className="field-label" id="agTools">Allowed tools</span>
            <div className="tags" role="list" aria-labelledby="agTools">
              {agent.tools === 'all'
                ? <span className="tag" style={TAG} role="listitem">All tools</span>
                : agent.tools.length === 0 ? <span className="muted">None</span>
                : agent.tools.map((t) => (
                  <span key={t} className={`tag mono${unknown?.includes(t) ? ' warn' : ''}`} style={TAG} role="listitem">{t}</span>
                ))}
            </div>
            {unknown && unknown.length > 0 ? (
              <span className="hint row warn"><Warn /><span>Not in Seal's list of tools: {unknown.join(', ')}. An agent is never offered a tool by {unknown.length > 1 ? 'these names' : 'that name'}.</span></span>
            ) : null}
          </div>
          <p className="t-meta">Agents can't be changed on this page yet.</p>
        </div>
      </div>
    </div>
  )
}
