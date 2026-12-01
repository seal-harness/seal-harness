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
