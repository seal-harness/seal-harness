import type { ProviderCard, Readiness } from '../../core/api/setup'

const NAMES: Record<string, string> = {
  anthropic: 'Anthropic',
  openai: 'OpenAI',
  ollama: 'Ollama (local)',
  'ollama-cloud': 'Ollama Cloud',
  openrouter: 'OpenRouter',
  'openai-compatible': 'OpenAI-compatible',
}

const ABOUT: Record<string, string> = {
  anthropic: 'Claude models. Needs an API key.',
  openai: 'GPT models. Needs an API key.',
  ollama: 'Models on this machine. No key.',
  'ollama-cloud': 'Hosted open models. Needs an API key.',
  openrouter: 'Many model vendors behind one API key.',
  'openai-compatible': 'Any server that speaks the OpenAI API. Needs an address and a key.',
}

export const providerName = (c: ProviderCard): string => NAMES[c.id] ?? c.label
export const providerAbout = (c: ProviderCard): string => ABOUT[c.id] ?? (c.configured ? 'Already set up.' : '')

/** A short label for Ollama's observed state, or nothing when there's nothing to say. */
export function readinessPill(r: Readiness | null, models: number | null): { text: string; tone: 'ok' | 'warn' } | null {
  switch (r) {
    case 'not-installed': return { text: 'Not installed', tone: 'warn' }
    case 'not-running': return { text: 'Not running', tone: 'warn' }
    case 'no-models': return { text: 'No models', tone: 'warn' }
    case 'ready': return { text: models === null ? 'Running' : `Running · ${models} models`, tone: 'ok' }
    default: return null
  }
}
