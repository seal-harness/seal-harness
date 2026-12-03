import { arr, bool, nullable, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

/** One agent definition as the gateway lists it. `tools` is 'all' or the allowed tool names. */
export type Agent = {
  id: string
  displayName: string | null
  provider: string | null
  model: string | null
  instructions: string | null
  tools: 'all' | string[]
  group: string | null
  isDefault: boolean
}

const tools: Decoder<'all' | string[]> = (v, at = '') => (v === 'all' || v === null || v === undefined ? 'all' : arr(str)(v, at))

const raw = obj({
  id: str,
  displayName: nullable(str),
  provider: nullable(str),
  model: nullable(str),
  system: nullable(str),
  tools,
  group: nullable(str),
  isDefault: nullable(bool),
})

export const agent: Decoder<Agent> = (v, at) => {
  const a = raw(v, at)
  return {
    id: a.id,
    displayName: a.displayName,
    provider: a.provider,
    model: a.model,
    instructions: a.system,
    tools: a.tools,
    group: a.group,
    isDefault: a.isDefault === true,
  }
}

export const listAgents = (ports: Ports): Promise<Result<Agent[]>> =>
  request(ports, { method: 'GET', path: '/api/agents' }, arr(agent))

/** The names of the tools an agent can be given, in the order Seal offers them. */
export const listTools = (ports: Ports): Promise<Result<string[]>> =>
  request(ports, { method: 'GET', path: '/api/tools' }, (v, at) => arr(obj({ name: str }))(v, at).map((t) => t.name))

/** What a create or a save sends. `group` '' means no group. */
export type AgentChange = {
  name: string
  provider: string
  model: string
  system: string
  tools: 'all' | string[]
  group: string
}

const path = (id: string) => `/api/agents/${encodeURIComponent(id)}`

/** Create an agent. The gateway replaces an agent with the same id, so callers check first. */
export const createAgent = (ports: Ports, id: string, change: AgentChange): Promise<Result<Agent>> =>
  request(ports, { method: 'POST', path: '/api/agents', body: { id, ...change } }, agent)

/** Replace an agent's fields; with `newId` it is renamed too. */
export const updateAgent = (ports: Ports, id: string, change: AgentChange, newId?: string): Promise<Result<Agent>> =>
  request(ports, { method: 'PUT', path: path(id), body: newId && newId !== id ? { ...change, new_id: newId } : change }, agent)

export const deleteAgent = (ports: Ports, id: string): Promise<Result<null>> =>
  request(ports, { method: 'DELETE', path: path(id) }, () => null)

/** Make an agent the one new sessions use, or with null use none. */
export const setDefaultAgent = (ports: Ports, id: string | null): Promise<Result<unknown>> =>
  request(ports, { method: 'PUT', path: '/api/agents/default', body: { agent: id } }, (v) => v)
