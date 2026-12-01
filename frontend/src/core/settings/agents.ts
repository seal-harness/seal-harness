import type { Result } from '../api/client'
import { createAgent, deleteAgent, listAgents, setDefaultAgent, updateAgent, type Agent, type AgentChange } from '../api/agents'
import type { Provider } from '../api/providers'
import { arr, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { createSettingsDrafts, driftOf, type Drift } from './drafts'
import { groupFieldProblem } from './groups'
import { createItemList } from './list'
import { providerLabel } from './providers'
import { createSelection } from './selection'

/** The fields of the agent form. `name` is the agent's id; an empty `displayName` shows the name. */
export type AgentFields = {
  name: string
  group: string
  displayName: string
  provider: string
  model: string
  instructions: string
  tools: 'all' | string[]
}

const toolsField: Decoder<'all' | string[]> = (v, at) => (v === 'all' ? 'all' : arr(str)(v, at))

const agentFields = obj<AgentFields>({
  name: str, group: str, displayName: str, provider: str, model: str, instructions: str, tools: toolsField,
})

export const EMPTY_AGENT: AgentFields = { name: '', group: '', displayName: '', provider: '', model: '', instructions: '', tools: 'all' }

export function fieldsOf(a: Agent): AgentFields {
  return {
    name: a.id,
    group: a.group ?? '',
    displayName: a.displayName && a.displayName !== a.id ? a.displayName : '',
    provider: a.provider ?? '',
    model: a.model ?? '',
    instructions: a.instructions ?? '',
    tools: a.tools === 'all' ? 'all' : [...a.tools],
  }
}

const sameTools = (a: AgentFields['tools'], b: AgentFields['tools']) =>
  a === 'all' || b === 'all' ? a === b : a.length === b.length && a.every((t) => b.includes(t))

export const sameFields = (a: AgentFields, b: AgentFields): boolean =>
  a.name === b.name && a.group === b.group && a.displayName === b.displayName && a.provider === b.provider
  && a.model === b.model && a.instructions === b.instructions && sameTools(a.tools, b.tools)

/** The name to show: the display name, or the id when there is none. */
export const agentTitle = (a: Agent): string => a.displayName?.trim() || a.id

export type AgentGroup = { label: string | null; agents: Agent[] }

/** Agents by group: those without a group first, then the groups by name, each in list order. */
export function groupAgents(agents: readonly Agent[]): AgentGroup[] {
  const byGroup = new Map<string | null, Agent[]>()
  for (const a of agents) {
    const g = a.group?.trim() || null
    byGroup.set(g, [...(byGroup.get(g) ?? []), a])
  }
  return [...byGroup.entries()]
    .sort(([a], [b]) => (a === null ? -1 : b === null ? 1 : a.localeCompare(b)))
    .map(([label, list]) => ({ label, agents: list }))
}

const NAME = /^[A-Za-z0-9_-]+$/

/**
 * Why the form can't be sent yet, or null. `own` is the agent being
 * edited, so keeping its own name is fine; a group it has from before
 * groups had to be plain names must be changed, since Seal refuses it.
 * The gateway would replace another agent with the same name, so that is
 * refused here.
 */
export function agentProblem(f: AgentFields, agents: readonly Agent[], own: Agent | null): string | null {
  const name = f.name.trim()
  if (!name) return 'Add a name.'
  if (!NAME.test(name)) return 'A name uses only letters, digits, dashes and underscores.'
  if (name === 'default') return 'The name "default" is taken by Seal. Pick a different name.'
  if (name !== own?.id && agents.some((a) => a.id === name)) return `Another agent is already called ${name}. Pick a different name.`
  const group = groupFieldProblem(f.group, own?.group ?? null)
  if (group) return group
  if (f.tools !== 'all' && f.tools.length === 0) return 'Tick at least one tool, or allow all tools.'
  return null
}

/** What the gateway is sent for the form. A blank display name shows the name. */
export function changeOf(f: AgentFields): AgentChange {
  return {
    name: f.displayName.trim() || f.name.trim(),
    provider: f.provider,
    model: f.model.trim(),
    system: f.instructions,
    tools: f.tools,
    group: f.group.trim(),
  }
}

const READINESS: Partial<Record<NonNullable<Provider['readiness']>, string>> = {
  'not-installed': 'not installed',
  'not-running': 'not running',
  'no-models': 'no models',
  'no-fitting-model': 'no model fits',
}

/** A provider in the agent form's list, with how ready it is, e.g. "Ollama (local) · running · 2 models". */
export function providerChoiceLabel(p: Provider): string {
  const label = providerLabel(p)
  if (p.readiness === 'ready') return `${label} · running${p.readinessModels === null ? '' : ` · ${p.readinessModels} ${p.readinessModels === 1 ? 'model' : 'models'}`}`
  const note = p.readiness ? READINESS[p.readiness] : undefined
  return note ? `${label} · ${note}` : label
}

/** The tools to list as ticks: Seal's own, then any the agent names that Seal doesn't have. */
export function toolChoices(known: readonly string[], tools: AgentFields['tools']): { name: string; known: boolean }[] {
  const out = known.map((name) => ({ name, known: true }))
  if (tools !== 'all') for (const t of tools) if (!known.includes(t)) out.push({ name: t, known: false })
  return out
}

/** The tool list with `name` ticked or not, in Seal's order. */
export function tickTool(tools: string[], name: string, on: boolean, order: readonly string[]): string[] {
  const next = on ? (tools.includes(name) ? tools : [...tools, name]) : tools.filter((t) => t !== name)
  const at = (t: string) => { const i = order.indexOf(t); return i < 0 ? order.length : i }
  return [...next].sort((a, b) => at(a) - at(b))
}

const refused = (message: string): Result<never> => ({ ok: false, error: { kind: 'refused', message } })

/** The Agents page: the list, the chosen agent and unsaved edits. Opening it only reads. */
export function createAgentsPage(ports: Ports) {
  const list = createItemList(() => listAgents(ports), (a: Agent) => a.id)
  const selection = createSelection(ports.tabStore, 'agents')
  const drafts = createSettingsDrafts(ports.tabStore, 'agents', agentFields)
  const newDrafts = createSettingsDrafts(ports.tabStore, 'agents-new', agentFields)
  const agents = () => list.get().data ?? []
  const newForm = () => newDrafts.get().items.form ?? EMPTY_AGENT
  return {
    list,
    selection,
    drafts,
    newDrafts,
    newForm,
    editNew(f: AgentFields) {
      newDrafts.set('form', sameFields(f, EMPTY_AGENT) ? null : f)
    },
    /** Leave the new-agent form; what was typed in it is dropped. */
    cancelNew() {
      newDrafts.set('form', null)
      selection.choose({ kind: 'none' })
    },
    /** Keep edited fields as a draft; edits that match the saved agent are no draft. */
    edit(a: Agent, f: AgentFields) {
      drafts.set(a.id, sameFields(f, fieldsOf(a)) ? null : f, fieldsOf(a))
    },
    revert(id: string) {
      drafts.set(id, null)
    },
    /** Whether `a`, as now stored, changed elsewhere since its draft started. */
    drift(a: Agent): Drift {
      const { items, bases } = drafts.get()
      return driftOf(items[a.id], bases[a.id], fieldsOf(a), sameFields)
    },
    /** Go on with the draft over the newer stored version; saving then replaces it. */
    keepMine(a: Agent) {
      drafts.rebase(a.id, fieldsOf(a))
    },
    /** Create the agent in the form, then open it. Nothing is sent while the form has a problem. */
    async create(): Promise<Result<unknown>> {
      const f = newForm()
      const problem = agentProblem(f, agents(), null)
      if (problem) return refused(problem)
      const id = f.name.trim()
      const r = await createAgent(ports, id, changeOf(f))
      if (r.ok || r.error.kind === 'unknown') {
        await list.reload()
        if (agents().some((a) => a.id === id)) {
          newDrafts.set('form', null)
          selection.choose({ kind: 'item', id })
          return { ok: true, value: null }
        }
      }
      return r
    },
    /**
     * Send the draft of one agent; a changed name renames it. On success
     * the list shows the agent as the gateway read it back. A draft whose
     * agent changed elsewhere is not sent until a version is chosen.
     */
    async save(id: string): Promise<Result<unknown>> {
      const sent = drafts.get().items[id]
      if (!sent) return refused('There is nothing to save.')
      const stored = agents().find((a) => a.id === id)
      if (!stored) return refused('This agent is no longer in the list.')
      if (driftOf(sent, drafts.get().bases[id], fieldsOf(stored), sameFields) === 'changed') {
        return refused('This agent was changed elsewhere. Choose a version before saving.')
      }
      const problem = agentProblem(sent, agents(), stored)
      if (problem) return refused(problem)
      const newId = sent.name.trim()
      const r = await updateAgent(ports, id, changeOf(sent), newId)
      if (r.ok && r.value.id !== id) {
        drafts.set(id, null)
        await list.reload()
        selection.choose({ kind: 'item', id: r.value.id })
      } else if (r.ok) {
        list.put(r.value)
        const now = drafts.get().items[id]
        if (now && sameFields(now, sent)) drafts.set(id, null)
        // Typed on while saving: the draft now starts from what was saved.
        else if (now) drafts.rebase(id, fieldsOf(r.value))
      } else if (r.error.kind === 'unknown') {
        await list.reload()
      }
      return r
    },
    /** Delete one agent, then load the list again: it shows what Seal really has. */
    async remove(id: string): Promise<Result<unknown>> {
      const r = await deleteAgent(ports, id)
      if (!r.ok && r.error.kind !== 'unknown') return r
      await list.reload()
      if (agents().some((a) => a.id === id)) {
        return r.ok ? refused('Seal still lists this agent.') : r
      }
      drafts.set(id, null)
      selection.choose({ kind: 'none' })
      return { ok: true, value: null }
    },
    /** Make an agent the one new sessions use, or with null use none; then load the list again. */
    async setDefault(id: string | null): Promise<Result<unknown>> {
      const r = await setDefaultAgent(ports, id)
      if (r.ok || r.error.kind === 'unknown') await list.reload()
      return r
    },
  }
}

export type AgentsPage = ReturnType<typeof createAgentsPage>
