import type { Agent } from '../api/agents'
import { defaultAgentId, modelOptions, startChoice } from './choices'

const agent = (id: string, more: Partial<Agent> = {}): Agent => ({
  id, displayName: null, provider: null, model: null, instructions: null, tools: 'all', group: null, isDefault: false, ...more,
})

it('lists the models of usable providers only, once each', () => {
  expect(modelOptions([
    { name: 'ollama', configured: true, models: ['gemma4:31b', 'gemma4:31b', 'qwen3'] },
    { name: 'anthropic', configured: false, models: ['claude'] },
  ])).toEqual([{ provider: 'ollama', model: 'gemma4:31b' }, { provider: 'ollama', model: 'qwen3' }])
})

it('sends nothing when nothing was chosen, so Seal uses its defaults', () => {
  expect(startChoice([agent('coder', { isDefault: true })], null, null)).toEqual({})
})

it('a chosen agent brings its own model unless a model is chosen too', () => {
  const agents = [agent('coder', { isDefault: true }), agent('writer', { provider: 'ollama', model: 'qwen3' }), agent('plain')]
  expect(startChoice(agents, 'writer', null)).toEqual({ agent: 'writer', provider: 'ollama', model: 'qwen3' })
  expect(startChoice(agents, 'plain', null)).toEqual({ agent: 'plain' })
  expect(startChoice(agents, 'writer', { provider: 'ollama', model: 'gemma4:31b' }))
    .toEqual({ agent: 'writer', provider: 'ollama', model: 'gemma4:31b' })
  expect(startChoice(agents, null, { provider: 'ollama', model: 'gemma4:31b' })).toEqual({ provider: 'ollama', model: 'gemma4:31b' })
})

it('names the default agent, if there is one', () => {
  expect(defaultAgentId([agent('a'), agent('b', { isDefault: true })])).toBe('b')
  expect(defaultAgentId([agent('a')])).toBeNull()
})

it("offers a usable provider's default model too, first, even when its list of models is empty", () => {
  expect(modelOptions(
    [
      { name: 'mock', configured: true, models: [] },
      { name: 'ollama', configured: true, models: ['qwen3', 'gemma4:31b'] },
      { name: 'anthropic', configured: false, models: [] },
    ],
    [
      { name: 'mock', defaultModel: 'mock-gpt' },
      { name: 'ollama', defaultModel: 'gemma4:31b' },
      { name: 'anthropic', defaultModel: 'claude' },
    ],
  )).toEqual([
    { provider: 'mock', model: 'mock-gpt' },
    { provider: 'ollama', model: 'gemma4:31b' },
    { provider: 'ollama', model: 'qwen3' },
  ])
})

it('offers the models a provider listed after the ones used often, once each', () => {
  expect(modelOptions(
    [
      { name: 'ollama-cloud', configured: true, models: ['qwen3-coder:480b'] },
      { name: 'anthropic', configured: false, models: [] },
    ],
    [
      { name: 'ollama-cloud', defaultModel: 'gpt-oss:120b', listedModels: ['deepseek-v3.1:671b', 'qwen3-coder:480b', 'gpt-oss:120b'] },
      { name: 'anthropic', defaultModel: null, listedModels: ['claude'] },
    ],
  )).toEqual([
    { provider: 'ollama-cloud', model: 'gpt-oss:120b' },
    { provider: 'ollama-cloud', model: 'qwen3-coder:480b' },
    { provider: 'ollama-cloud', model: 'deepseek-v3.1:671b' },
  ])
})
