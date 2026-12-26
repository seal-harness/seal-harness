import type { Provider } from '../../core/api/providers'
import { providerChoiceLabel, tickTool, toolChoices, type AgentFields } from '../../core/settings/agents'
import type { ModelOption } from '../../core/sessions/choices'
import { groupFieldProblem } from '../../core/settings/groups'
import { isSetUp } from '../../core/settings/providers'
import { FieldError } from '../automation/FieldError'
import { Warn } from './icons'

const TOP = { alignItems: 'flex-start' }

/** What Seal knows that the form offers: providers, their models and the tools. Null while not loaded. */
export type AgentFacts = { providers: Provider[]; models: ModelOption[]; tools: string[] | null }

/** The fields of an agent, for a new one (`renames` false) or one being edited, whose group is `savedGroup`. */
export function AgentForm({ id, f, onChange, facts, renames, savedGroup = null }: {
  id: string
  f: AgentFields
  onChange: (f: AgentFields) => void
  facts: AgentFacts
  renames: boolean
  savedGroup?: string | null
}) {
  const set = (part: Partial<AgentFields>) => onChange({ ...f, ...part })
  const offered = facts.providers.filter(isSetUp)
  const current = f.provider && !offered.some((p) => p.name === f.provider) ? f.provider : null
  const suggested = [...new Set(facts.models.filter((m) => m.provider === f.provider).map((m) => m.model))]
  const known = facts.tools ?? []
  const choices = toolChoices(known, f.tools)
  const unknown = choices.filter((c) => !c.known).map((c) => c.name)
  const ticked = f.tools === 'all' ? [] : f.tools
  const groupWrong = groupFieldProblem(f.group, savedGroup)
  return (
    <div className="editor-form">
      <div className="row-16" style={TOP}>
        <div className="field grow">
          <label htmlFor={`${id}Name`}>Name</label>
          <input id={`${id}Name`} className="input mono" type="text" autoComplete="off" value={f.name} onChange={(e) => set({ name: e.target.value })} aria-describedby={`${id}NameHint`} />
          <span className="hint" id={`${id}NameHint`}>Letters, digits, dashes and underscores.{renames ? ' Changing it renames the agent.' : ''}</span>
        </div>
        <div className="field grow">
          <label htmlFor={`${id}Group`}>Group</label>
          <input id={`${id}Group`} className={groupWrong ? 'input is-bad' : 'input'} type="text" autoComplete="off" value={f.group} onChange={(e) => set({ group: e.target.value })}
            aria-invalid={groupWrong ? true : undefined} aria-describedby={groupWrong ? `${id}GroupError` : `${id}GroupHint`} />
          {groupWrong ? <FieldError id={`${id}GroupError`} text={groupWrong} /> : <span className="hint" id={`${id}GroupHint`}>Optional. Agents of one group are listed together.</span>}
        </div>
      </div>
      <div className="field">
        <label htmlFor={`${id}Shown`}>Display name</label>
        <input id={`${id}Shown`} className="input" type="text" autoComplete="off" value={f.displayName} placeholder={f.name} onChange={(e) => set({ displayName: e.target.value })} aria-describedby={`${id}ShownHint`} />
        <span className="hint" id={`${id}ShownHint`}>Optional. Shown in lists in place of the name.</span>
      </div>
      <div className="row-16" style={TOP}>
        <div className="field grow">
          <label htmlFor={`${id}Prov`}>Provider</label>
          <select id={`${id}Prov`} className="select" value={f.provider} onChange={(e) => set({ provider: e.target.value })}>
            <option value="">None</option>
            {offered.map((p) => <option key={p.name} value={p.name}>{providerChoiceLabel(p)}</option>)}
            {current ? <option value={current}>{current} · not set up</option> : null}
          </select>
        </div>
        <div className="field grow">
          <label htmlFor={`${id}Model`}>Model</label>
          <input id={`${id}Model`} className="input" type="text" autoComplete="off" list={`${id}ModelList`} value={f.model} onChange={(e) => set({ model: e.target.value })} aria-describedby={`${id}ModelHint`} />
          <datalist id={`${id}ModelList`}>{suggested.map((m) => <option key={m} value={m} />)}</datalist>
          <span className="hint" id={`${id}ModelHint`}>{suggested.length > 0 ? 'Pick one the provider offers, or type a name.' : 'Type the name exactly as the provider writes it.'}</span>
        </div>
      </div>
      <div className="field">
        <label htmlFor={`${id}Prompt`}>Instructions</label>
        <textarea id={`${id}Prompt`} className="textarea mono" rows={8} value={f.instructions} onChange={(e) => set({ instructions: e.target.value })} aria-describedby={`${id}PromptHint`} />
        <span className="hint" id={`${id}PromptHint`}>The agent's system prompt. Optional.</span>
      </div>
      <div className="field" role="radiogroup" aria-labelledby={`${id}Tools`}>
        <span className="field-label" id={`${id}Tools`}>Allowed tools</span>
        <div className="row-12">
          <label className={f.tools === 'all' ? 'option grow is-selected' : 'option grow'}>
            <input type="radio" name={`${id}Tools`} checked={f.tools === 'all'} onChange={() => set({ tools: 'all' })} /><span className="strong">All tools</span>
          </label>
          <label className={f.tools !== 'all' ? 'option grow is-selected' : 'option grow'}>
            <input type="radio" name={`${id}Tools`} checked={f.tools !== 'all'} onChange={() => { if (f.tools === 'all') set({ tools: [] }) }} /><span className="strong">Only the ones ticked</span>
          </label>
        </div>
        {f.tools === 'all' ? <span className="hint">The agent may use every tool, including ones Seal adds later.</span>
          : facts.tools === null && choices.length === 0 ? <span className="hint">Loading Seal's tools…</span>
          : (
            <div className="tool-ticks" role="group" aria-label="Tools">
              {choices.map((c) => (
                <label key={c.name} className={c.known ? 'check' : 'check warn'}>
                  <input type="checkbox" checked={ticked.includes(c.name)} onChange={(e) => set({ tools: tickTool(ticked, c.name, e.target.checked, known) })} />
                  <span className="mono">{c.name}</span>
                </label>
              ))}
            </div>
          )}
        {unknown.length > 0 ? (
          <span className="hint row warn"><Warn /><span>Not in Seal's list of tools: {unknown.join(', ')}. An agent is never offered a tool by {unknown.length > 1 ? 'these names' : 'that name'}.</span></span>
        ) : null}
      </div>
    </div>
  )
}
