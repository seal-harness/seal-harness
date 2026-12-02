import { choiceLabel, defaultModelText, enterChoice, isTyped, modelRows, readinessLabel, restoredModel, usableProviders, type ModelFacts, type ProviderFacts } from './modelBox'

const facts = (name: string, more: Partial<ProviderFacts> = {}): ProviderFacts => ({
  name, isDefault: false, defaultModel: null, readiness: null, readinessModels: null, ...more,
})

const ollama = facts('ollama', { isDefault: true, defaultModel: 'llama3.2', readiness: 'ready', readinessModels: 1 })
const mock = facts('mockai', { defaultModel: 'mock-gpt' })

const box: ModelFacts = {
  providers: [ollama, mock],
  options: [
    { provider: 'ollama', model: 'llama3.2' }, { provider: 'ollama', model: 'qwen3' },
    { provider: 'mockai', model: 'mock-gpt' },
  ],
  typedBefore: ['mock-gpt-mini'],
  defaultText: 'Default (llama3.2 · ollama)',
}

const texts = (rows: ReturnType<typeof modelRows>) => rows.map((r) => `${r.kind}:${r.text}${r.kind === 'pick' && r.note ? ` [${r.note}]` : ''}`)

it('names a model with its provider', () => {
  expect(choiceLabel({ provider: 'mockai', model: 'mock-gpt' })).toBe('mock-gpt · mockai')
})

it("labels Ollama's readiness the way the old app did", () => {
  expect(readinessLabel('ready', 1)).toBe('Ready · 1 Model')
  expect(readinessLabel('ready', 3)).toBe('Ready · 3 Models')
  expect(readinessLabel('ready', null)).toBe('Ready')
  expect(readinessLabel('not-running', null)).toBe('Not Running')
  expect(readinessLabel('pending', null)).toBe('')
  expect(readinessLabel(null, null)).toBe('')
})

it('offers only providers that can be used, the default first', () => {
  const gone = facts('ollama', { readiness: 'not-installed' })
  expect(usableProviders(
    [{ name: 'mockai', configured: true, models: [] }, { name: 'ollama', configured: true, models: [] }, { name: 'anthropic', configured: false, models: [] }],
    [facts('mockai'), facts('anthropic'), gone],
  ).map((p) => p.name)).toEqual(['mockai'])
  expect(usableProviders(
    [{ name: 'mockai', configured: true, models: [] }, { name: 'ollama', configured: true, models: [] }],
    [mock, ollama],
  ).map((p) => p.name)).toEqual(['ollama', 'mockai'])
})

it('with nothing typed, lists Default, then every model grouped by provider, marking the defaults and the readiness', () => {
  expect(texts(modelRows(box, '', null))).toEqual([
    'default:Default (llama3.2 · ollama)',
    'heading:ollama (default) (Ready · 1 Model)',
    'pick:llama3.2 · ollama [default]',
    'pick:qwen3 · ollama',
    'heading:mockai',
    'pick:mock-gpt · mockai [default]',
    'heading:Typed before',
    'pick:mock-gpt-mini · ollama',
  ])
})

it('says the models are loading while its lists load', () => {
  const loading = { ...box, providers: [], options: [], typedBefore: [], loading: true }
  expect(texts(modelRows(loading, '', null))).toEqual(['default:Default (llama3.2 · ollama)', 'loading:Loading models…'])
  expect(texts(modelRows({ ...box, loading: true }, '', null)).slice(-1)).toEqual(['loading:Loading models…'])
  expect(texts(modelRows(box, '', null))).not.toContain('loading:Loading models…')
})

it('shows the whole list again while the box still shows the current choice', () => {
  const current = { provider: 'mockai', model: 'mock-gpt' }
  expect(modelRows(box, 'mock-gpt · mockai', current)).toHaveLength(8)
  // A model typed before goes with the provider in use.
  expect(texts(modelRows(box, 'mock-gpt · mockai', current)).slice(-1)).toEqual(['pick:mock-gpt-mini · mockai'])
})

it('filters by what is typed and offers the typed name with each provider', () => {
  expect(texts(modelRows(box, 'mini', null))).toEqual([
    'heading:Use the name as typed',
    'typed:mini · ollama',
    'typed:mini · mockai',
    'heading:Typed before',
    'pick:mock-gpt-mini · ollama',
  ])
  expect(texts(modelRows(box, 'qwen', null))).toEqual([
    'heading:Use the name as typed',
    'typed:qwen · ollama',
    'typed:qwen · mockai',
    'heading:ollama (default) (Ready · 1 Model)',
    'pick:qwen3 · ollama',
  ])
})

it('does not offer a typed name again for a provider that lists it', () => {
  expect(texts(modelRows(box, 'qwen3', null)).slice(0, 3)).toEqual([
    'heading:Use the name as typed',
    'typed:qwen3 · mockai',
    'heading:ollama (default) (Ready · 1 Model)',
  ])
})

it('Enter takes a listed model typed in full, else the typed name with the first provider', () => {
  expect(enterChoice(box, 'qwen3', null)).toEqual({ provider: 'ollama', model: 'qwen3' })
  expect(enterChoice(box, ' mock-gpt ', null)).toEqual({ provider: 'mockai', model: 'mock-gpt' })
  expect(enterChoice(box, 'my-model', null)).toEqual({ provider: 'ollama', model: 'my-model' })
  expect(enterChoice(box, 'my-model', { provider: 'mockai', model: 'mock-gpt' })).toEqual({ provider: 'mockai', model: 'my-model' })
  expect(enterChoice(box, 'mock-gpt · mockai', null)).toEqual({ provider: 'mockai', model: 'mock-gpt' })
  expect(enterChoice(box, '  ', { provider: 'mockai', model: 'mock-gpt' })).toBeNull()
  expect(enterChoice({ ...box, providers: [] }, 'x', null)).toBeNull()
})

it('says which model Default means', () => {
  expect(defaultModelText({ agentModel: null, agentChosen: false, defaultAgentModel: null, providers: [mock, ollama] })).toBe('Default (llama3.2 · ollama)')
  expect(defaultModelText({ agentModel: null, agentChosen: false, defaultAgentModel: { provider: 'mockai', model: 'mock-gpt' }, providers: [ollama] }))
    .toBe('Default (mock-gpt · mockai)')
  expect(defaultModelText({ agentModel: { provider: 'mockai', model: 'x' }, agentChosen: true, defaultAgentModel: null, providers: [ollama] }))
    .toBe("The agent's (x · mockai)")
  expect(defaultModelText({ agentModel: null, agentChosen: false, defaultAgentModel: null, providers: [mock] })).toBe('Default')
})

it("with a repository, an empty box means the repository agent's model, else the default", () => {
  expect(defaultModelText({ repo: true, agentModel: null, agentChosen: false, defaultAgentModel: { provider: 'mockai', model: 'mock-gpt' }, providers: [ollama] }))
    .toBe("The repository agent's, else mock-gpt · mockai")
  expect(defaultModelText({ repo: true, agentModel: null, agentChosen: false, defaultAgentModel: null, providers: [mock] }))
    .toBe("The repository agent's, else the default")
})

it('brings back the model last started with while its provider can still be used', () => {
  expect(restoredModel({ provider: 'mockai', model: 'mock-gpt-mini' }, box)).toEqual({ provider: 'mockai', model: 'mock-gpt-mini' })
  expect(restoredModel({ provider: 'gone', model: 'x' }, box)).toBeNull()
  expect(restoredModel({ provider: '', model: '' }, box)).toBeNull()
  expect(restoredModel(null, box)).toBeNull()
})

it('tells a typed model from a listed one', () => {
  expect(isTyped({ provider: 'mockai', model: 'mock-gpt' }, box)).toBe(false)
  expect(isTyped({ provider: 'mockai', model: 'mock-gpt-mini' }, box)).toBe(true)
  expect(isTyped(null, box)).toBe(false)
})
