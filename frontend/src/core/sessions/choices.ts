import type { Agent } from '../api/agents'
import type { ProviderModels } from '../api/sessions'
import type { StartChoice } from './start'

export type ModelOption = { provider: string; model: string }

/** Every model of a provider that can be used now, once each, in the gateway's order. */
export function modelOptions(providers: ProviderModels[]): ModelOption[] {
  const out: ModelOption[] = []
  for (const p of providers) {
    if (!p.configured) continue
    for (const model of p.models) {
      if (!out.some((o) => o.provider === p.name && o.model === model)) out.push({ provider: p.name, model })
    }
  }
  return out
}

export function defaultAgentId(agents: Agent[]): string | null {
  return agents.find((a) => a.isDefault)?.id ?? null
}

/**
 * What to send when creating the session. `null` means "Seal's default".
 * A chosen agent brings its own provider and model, because the gateway
 * would otherwise use the default agent's; a chosen model wins over both.
 */
export function startChoice(agents: Agent[], agentId: string | null, model: ModelOption | null): StartChoice {
  const choice: StartChoice = {}
  if (agentId !== null) {
    choice.agent = agentId
    const a = agents.find((x) => x.id === agentId)
    if (a?.provider && a.model) { choice.provider = a.provider; choice.model = a.model }
  }
  if (model) { choice.provider = model.provider; choice.model = model.model }
  return choice
}
