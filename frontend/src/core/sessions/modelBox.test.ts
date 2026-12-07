import { choiceLabel, defaultModelText, enterChoice, firstModel, isTyped, modelRows, providerHeading, readinessLabel, restoredModel, usableProviders, type ModelFacts, type ProviderFacts } from './modelBox'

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

it("labels Ollama's readiness as the server reports it", () => {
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

it('lists only the chosen provider\'s models, marking its default, then the names typed before', () => {
  expect(texts(modelRows(box, 'ollama', '', null))).toEqual([
    'pick:llama3.2 [default]',
    'pick:qwen3',
    'heading:Typed before',
    'pick:mock-gpt-mini',
  ])
  expect(texts(modelRows(box, 'mockai', '', null))).toEqual([
    'pick:mock-gpt [default]',
    'heading:Typed before',
    'pick:mock-gpt-mini',
  ])
  expect(modelRows(box, 'mockai', '', null).flatMap((r) => (r.kind === 'pick' ? [r.choice.provider] : []))).toEqual(['mockai', 'mockai'])
})

it('says the models are loading while its lists load', () => {
  const loading = { ...box, providers: [], options: [], typedBefore: [], loading: true }
  expect(texts(modelRows(loading, 'ollama', '', null))).toEqual(['loading:Loading models…'])
  expect(texts(modelRows({ ...box, loading: true }, 'ollama', '', null)).slice(-1)).toEqual(['loading:Loading models…'])
  expect(texts(modelRows(box, 'ollama', '', null))).not.toContain('loading:Loading models…')
})

it('shows the whole list again while the box still shows the current choice', () => {
  expect(modelRows(box, 'ollama', 'qwen3', { provider: 'ollama', model: 'qwen3' })).toHaveLength(4)
})

it("filters by what is typed and offers the typed name with the chosen provider", () => {
  expect(texts(modelRows(box, 'ollama', 'mini', null))).toEqual([
    'typed:Use "mini"',
    'heading:Typed before',
    'pick:mock-gpt-mini',
  ])
  expect(texts(modelRows(box, 'ollama', 'qwen', null))).toEqual(['typed:Use "qwen"', 'pick:qwen3'])
  expect(modelRows(box, 'mockai', 'qwen', null).find((r) => r.kind === 'typed')).toMatchObject({ choice: { provider: 'mockai', model: 'qwen' } })
})

it('does not offer a typed name again when the provider lists it', () => {
  expect(texts(modelRows(box, 'ollama', 'qwen3', null))).toEqual(['pick:qwen3'])
})

it('Enter takes the typed name with the chosen provider; a blank box keeps the choice', () => {
  expect(enterChoice('ollama', 'qwen3', null)).toEqual({ provider: 'ollama', model: 'qwen3' })
  expect(enterChoice('mockai', ' my-model ', { provider: 'ollama', model: 'llama3.2' })).toEqual({ provider: 'mockai', model: 'my-model' })
  expect(enterChoice('mockai', '  ', { provider: 'mockai', model: 'mock-gpt' })).toEqual({ provider: 'mockai', model: 'mock-gpt' })
  expect(enterChoice('mockai', '', null)).toBeNull()
})

it("a newly chosen provider starts on its default model, else its first, else none", () => {
  expect(firstModel(box, 'mockai')).toEqual({ provider: 'mockai', model: 'mock-gpt' })
  expect(firstModel({ ...box, providers: [facts('ollama')] }, 'ollama')).toEqual({ provider: 'ollama', model: 'llama3.2' })
  expect(firstModel({ ...box, providers: [facts('bare')], options: [] }, 'bare')).toBeNull()
})

it('labels a provider with whether it is the default and its readiness', () => {
  expect(providerHeading(ollama)).toBe('ollama (default) (Ready · 1 Model)')
  expect(providerHeading(mock)).toBe('mockai')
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
