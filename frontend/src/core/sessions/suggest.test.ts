import type { Agent } from '../api/agents'
import type { Suggestions } from '../api/suggest'
import type { MachinePicker } from '../machines/picker'
import type { ModelFacts, ProviderFacts } from './modelBox'
import { clearGuess, effective, mergeGuesses, openFields, worthAsking, NONE_AGENT, type Baseline, type EffectiveCtx, type FormValues } from './suggest'

const agent = (id: string, more: Partial<Agent> = {}): Agent => ({
  id, displayName: null, provider: null, model: null, instructions: null, tools: 'all', group: null, isDefault: false, ...more,
})

// The default agent names its own model; the other one names none.
const agents = [
  agent('coder', { displayName: 'Coder', provider: 'anthropic', model: 'sonnet', isDefault: true }),
  agent('reviewer'),
]

const pfacts = (name: string, more: Partial<ProviderFacts> = {}): ProviderFacts => ({
  name, isDefault: false, defaultModel: null, readiness: null, readinessModels: null, ...more,
})

const facts: ModelFacts = {
  providers: [pfacts('anthropic', { isDefault: true, defaultModel: 'sonnet' })],
  options: [],
  typedBefore: [],
  defaultText: 'Default (sonnet · anthropic)',
}

const picker = (names: string[], defaultName: string | null): MachinePicker => ({ names, defaultName, shown: names.length > 1 })

const baseCtx = (more: Partial<EffectiveCtx> = {}): EffectiveCtx => ({
  agents,
  picker: picker([], null),
  hasRepo: false,
  noAgent: false,
  defaultProvider: 'anthropic',
  defaultAgentId: 'coder',
  modelFacts: facts,
  ...more,
})

const blank = (more: Partial<FormValues> = {}): FormValues => ({
  repo: '', agentId: null, noAgent: false, model: null, machine: null, ...more,
})

const A = 'https://github.com/acme/a.git'
const B = 'https://github.com/acme/b.git'
const repoGuess: Suggestions = { repo: { value: A, probability: 0.9 } }

describe('when a message is worth asking about', () => {
  it('one word is not a task description', () => {
    expect(worthAsking('fix')).toBe(false)
  })
  it('three words are not enough', () => {
    expect(worthAsking('fix flaky test')).toBe(false)
  })
  it('four words are', () => {
    // Exactly four, to pin the boundary: 'fix the flaky cron test' is FIVE words
    // and so would also pass a wrong `>= 5` threshold.
    expect(worthAsking('fix the flaky cron')).toBe(true)
    expect(worthAsking('fix the flaky cron test')).toBe(true)
  })
  it('a slash command is run, not sent to an agent, so it says nothing', () => {
    expect(worthAsking('/help')).toBe(false)
    expect(worthAsking('/help me fix the flaky cron test')).toBe(false)
  })
  it('whitespace is not a description', () => {
    expect(worthAsking('')).toBe(false)
    expect(worthAsking('   \n\t ')).toBe(false)
  })
})

describe('merging a proposal into the form', () => {
  it('fills a field that is open', () => {
    const { values, guessed } = mergeGuesses(blank(), {}, repoGuess, {}, {}, baseCtx(), new Set())
    expect(values.repo).toBe(A)
    expect([...guessed]).toEqual(['repo'])
  })

  it('never overwrites a field the person set', () => {
    const v = blank({ repo: 'https://github.com/acme/mine.git' })
    const { values, guessed } = mergeGuesses(v, {}, repoGuess, { repo: true }, {}, baseCtx(), new Set())
    expect(values).toEqual(v)
    expect(guessed.size).toBe(0)
  })

  it('never re-fills a field whose guess was cleared', () => {
    const { values, guessed } = mergeGuesses(blank(), {}, repoGuess, {}, { repo: true }, baseCtx(), new Set())
    expect(values.repo).toBe('')
    expect(guessed.size).toBe(0)
  })

  it('a newer guess replaces an older one in a field nobody touched', () => {
    const first = mergeGuesses(blank(), {}, repoGuess, {}, {}, baseCtx(), new Set())
    const second = mergeGuesses(first.values, {}, { repo: { value: B, probability: 0.9 } }, {}, {}, baseCtx(), new Set())
    expect(second.values.repo).toBe(B)
    expect([...second.guessed]).toEqual(['repo'])
  })

  it('a guess equal to what the field already shows is not a guess at all', () => {
    // The machine picker shows Default (local) while nothing was chosen: guessing it changes nothing.
    const shownCtx = baseCtx({ picker: picker(['local', 'beast'], 'local') })
    const m = mergeGuesses(blank(), {}, { machine: { value: 'local', probability: 0.9 } }, {}, {}, shownCtx, new Set())
    expect(m.values.machine).toBeNull()
    expect(m.guessed.size).toBe(0)

    // Without a repository the agent picker shows Default (coder), so guessing coder pins nothing:
    // no value is added to what the page sends, and no marker claims otherwise.
    const a = mergeGuesses(blank(), {}, { agent: { value: 'coder', probability: 0.9 } }, {}, {}, baseCtx(), new Set())
    expect(a.values.agentId).toBeNull()
    expect(a.guessed.size).toBe(0)
  })

  it('an agent guess is NOT applied while a repository is set: the repository owns its agent', () => {
    // The repository decides its agent -- its `.agents/agents.md` when it has one,
    // Seal's default when it does not -- and which of those it is only becomes
    // known after the clone. Pinning an id here would silently disable the
    // repository's agent with a marker claiming it was merely a guess.
    const { values, guessed } = mergeGuesses(blank({ repo: A }), {}, { agent: { value: 'coder', probability: 0.9 } }, {}, {}, baseCtx({ hasRepo: true }), new Set())
    expect(values.agentId).toBeNull()
    expect(values.noAgent).toBe(false)
    expect([...guessed]).toEqual([])
  })

  it('"None" IS applied with a repository, because a repository does not override that choice', () => {
    const { values, guessed } = mergeGuesses(blank({ repo: A }), {}, { agent: { value: NONE_AGENT, probability: 0.9 } }, {}, {}, baseCtx({ hasRepo: true }), new Set())
    expect(values.noAgent).toBe(true)
    expect([...guessed]).toEqual(['agent'])
  })

  it('a model guess applies its provider and model together', () => {
    const { values, guessed } = mergeGuesses(blank(), {}, { model: { value: 'mockai::mock-gpt', probability: 0.8 } }, {}, {}, baseCtx(), new Set())
    expect(values.model).toEqual({ provider: 'mockai', model: 'mock-gpt' })
    expect([...guessed]).toEqual(['model'])
  })

  it('a machine guess is written only where the picker offers it', () => {
    const shownCtx = baseCtx({ picker: picker(['local', 'beast'], 'local') })
    const { values, guessed } = mergeGuesses(blank(), {}, { machine: { value: 'beast', probability: 0.9 } }, {}, {}, shownCtx, new Set())
    expect(values.machine).toBe('beast')
    expect([...guessed]).toEqual(['machine'])
  })

  it('a repository guess that is only whitespace names nothing', () => {
    const { values, guessed } = mergeGuesses(blank(), {}, { repo: { value: '   ', probability: 0.9 } }, {}, {}, baseCtx(), new Set())
    expect(values.repo).toBe('')
    expect(guessed.size).toBe(0)
  })

  it('a model wire value splits at the first ::, so a name holding one keeps it', () => {
    const { values } = mergeGuesses(blank(), {}, { model: { value: 'mockai::gpt::mini', probability: 0.8 } }, {}, {}, baseCtx(), new Set())
    expect(values.model).toEqual({ provider: 'mockai', model: 'gpt::mini' })
    // Nothing to apply when the value names no model.
    const empty = mergeGuesses(blank(), {}, { model: { value: 'mockai::', probability: 0.8 } }, {}, {}, baseCtx(), new Set())
    expect(empty.values.model).toBeNull()
    expect(empty.guessed.size).toBe(0)
  })

  it('a focused or open control is left alone', () => {
    const s: Suggestions = { repo: { value: A, probability: 0.9 }, model: { value: 'anthropic::sonnet', probability: 0.9 } }
    const one = mergeGuesses(blank(), {}, s, {}, {}, baseCtx(), new Set(['model']))
    expect(one.values.repo).toBe(A)
    expect(one.values.model).toBeNull()
    expect([...one.guessed]).toEqual(['repo'])

    const both = mergeGuesses(blank(), {}, s, {}, {}, baseCtx(), new Set(['repo', 'model']))
    expect(both.values).toEqual(blank())
    expect(both.guessed.size).toBe(0)
  })

  it('a guess stands only while the field still holds it', () => {
    const s: Suggestions = { repo: { value: A, probability: 0.9 }, model: { value: 'anthropic::sonnet', probability: 0.9 } }
    const first = mergeGuesses(blank(), {}, s, {}, {}, baseCtx(), new Set())
    expect([...first.guessed]).toEqual(['repo', 'model'])
    // The person changes the repository by hand and clears the model: nothing stands any more.
    const after = mergeGuesses(first.values, {}, s, { repo: true }, { model: true }, baseCtx(), new Set())
    expect(after.guessed.size).toBe(0)
    expect(after.values).toEqual(first.values)
  })

  it('a repository guessed in the same answer leaves the agent alone, so the repository keeps its own', () => {
    // The repository is applied first, and a repository owns its agent. Naming a
    // specific agent in the same answer would pin it and disable the repository's
    // .agents/agents.md -- which Seal only discovers after the clone.
    const both: Suggestions = {
      repo: { value: A, probability: 0.9 },
      agent: { value: 'coder', probability: 0.9 },
    }
    const { values, guessed } = mergeGuesses(blank(), {}, both, {}, {}, baseCtx(), new Set())
    expect(values.repo).toBe(A)
    expect(values.agentId).toBeNull()
    expect([...guessed]).toEqual(['repo'])
  })

  it('a summary of what stands is answered from the merge, never stored', () => {
    const s: Suggestions = { repo: { value: A, probability: 0.9 } }
    // While the guess stands, there is something to say.
    expect(mergeGuesses(blank(), {}, s, {}, {}, baseCtx(), new Set()).guessed.size).toBe(1)
    // Cleared by the person: the line has nothing left to name.
    expect(mergeGuesses(blank({ repo: A }), {}, s, {}, { repo: true }, baseCtx(), new Set()).guessed.size).toBe(0)
    // Changed by hand to another repository: likewise.
    const changed = mergeGuesses(blank({ repo: B }), {}, s, { repo: true }, {}, baseCtx(), new Set())
    expect(changed.guessed.size).toBe(0)
    expect(changed.values.repo).toBe(B)
  })

  it('a guess of the value already restored from the baseline marks nothing', () => {
    // The page restores the last repository and model before it asks, so a guess
    // naming that same value changed nothing and must not claim it did.
    const b: Baseline = { repo: A, model: { provider: 'anthropic', model: 'claude-sonnet-4' } }
    const restored = blank({ repo: A, model: { provider: 'anthropic', model: 'claude-sonnet-4' } })
    const s: Suggestions = { repo: { value: A, probability: 0.9 }, model: { value: 'anthropic::claude-sonnet-4', probability: 0.9 } }
    expect(mergeGuesses(restored, b, s, {}, {}, baseCtx(), new Set()).guessed.size).toBe(0)
  })

  it('an answer identical to the one already applied is a no-op, so it marks nothing', () => {
    // The no-op row of the precedence table reads on the field's *effective* value,
    // and a field a guess already filled shows exactly that guess. The merge is
    // answered per answer rather than remembered (the summary line is derived, not
    // stored), so the same value coming back is a no-op. Pinned so the page knows
    // what it is given rather than discovering it.
    const s: Suggestions = { repo: { value: A, probability: 0.9 } }
    const once = mergeGuesses(blank(), {}, s, {}, {}, baseCtx(), new Set())
    expect([...once.guessed]).toEqual(['repo'])
    const twice = mergeGuesses(once.values, {}, s, {}, {}, baseCtx(), new Set())
    expect(twice.values).toEqual(once.values)
    expect(twice.guessed.size).toBe(0)
  })
})

describe('the synthetic "no agent" candidate', () => {
  it('applies as the "None" page state, never as an agent id', () => {
    // The server's agent list ends with a `none` option meaning "run without an
    // agent". Writing `agentId: 'none'` would name a def that does not exist and
    // render a blank picker, so it must become the page's own state.
    const out = mergeGuesses(blank({ repo: 'https://github.com/acme/w' }), {}, { agent: { value: NONE_AGENT, probability: 0.9 } }, {}, {}, baseCtx(), new Set())
    expect(out.values.noAgent).toBe(true)
    expect(out.values.agentId).toBeNull()
    expect([...out.guessed]).toEqual(['agent'])
  })

  it('is a no-op when the page is already "None", so nothing is claimed', () => {
    const already = blank({ repo: 'https://github.com/acme/w', noAgent: true })
    const out = mergeGuesses(already, {}, { agent: { value: NONE_AGENT, probability: 0.9 } }, {}, {}, baseCtx(), new Set())
    expect(out.values).toEqual(already)
    expect(out.guessed.size).toBe(0)
  })

  it('a real agent id is written as an id when there is NO repository to own it', () => {
    // 'reviewer' differs from the default ('coder'), so this is a genuine change
    // rather than the no-op a guess of the default would be.
    const out = mergeGuesses(blank(), {}, { agent: { value: 'reviewer', probability: 0.9 } }, {}, {}, baseCtx(), new Set())
    expect(out.values.agentId).toBe('reviewer')
    expect(out.values.noAgent).toBe(false)
  })
})

describe('the fields worth asking about', () => {
  const all = { machine: true, agentFile: false }
  it('every field with a markable control', () => {
    expect(openFields(blank(), {}, {}, all)).toEqual(['repo', 'agent', 'model', 'machine'])
  })
  it('no machine while the machine picker is not shown', () => {
    expect(openFields(blank(), {}, {}, { machine: false, agentFile: false })).toEqual(['repo', 'agent', 'model'])
  })
  it('no agent while an agent file is in use', () => {
    expect(openFields(blank(), {}, {}, { machine: true, agentFile: true })).toEqual(['repo', 'model', 'machine'])
  })
  it('no agent once the person asked for none', () => {
    expect(openFields(blank({ noAgent: true }), {}, {}, all)).toEqual(['repo', 'model', 'machine'])
  })
  it('no agent once a repository is set, because the repository owns its agent', () => {
    // Seal picks between the repository's .agents/agents.md and its own default
    // only after the clone, so an agent question cannot be answered correctly
    // before Start -- and asking spends an option on an answer we discard.
    expect(openFields(blank({ repo: A }), {}, {}, all)).toEqual(['repo', 'model', 'machine'])
  })
  it('no field the person set or cleared', () => {
    expect(openFields(blank(), { repo: true }, { model: true }, all)).toEqual(['agent', 'machine'])
  })
})

describe('what each field is effectively set to', () => {
  it('names a model as provider::model', () => {
    expect(effective('model', blank({ model: { provider: 'ollama', model: 'qwen3' } }), baseCtx())).toBe('ollama::qwen3')
  })
  it("a model nobody chose is the agent's, then the default agent's, then the default provider's", () => {
    expect(effective('model', blank({ agentId: 'coder' }), baseCtx())).toBe('anthropic::sonnet')
    expect(effective('model', blank(), baseCtx())).toBe('anthropic::sonnet')
    const noAgentModels = baseCtx({ agents: [agent('coder', { isDefault: true })] })
    expect(effective('model', blank(), noAgentModels)).toBe('anthropic::sonnet')
  })
  it('is unknown when a repository may bring its own agent', () => {
    expect(effective('agent', blank(), baseCtx({ hasRepo: true }))).toBeNull()
    expect(effective('model', blank(), baseCtx({ hasRepo: true }))).toBeNull()
  })

  it("falls back to the provider marked default when the page names no default provider", () => {
    expect(effective('model', blank(), baseCtx({ defaultProvider: null }))).toBe('anthropic::sonnet')
    const none = baseCtx({ defaultProvider: null, agents: [], modelFacts: { ...facts, providers: [] } })
    expect(effective('model', blank(), none)).toBeNull()
  })

  it('a default provider the box does not list falls back to the one marked default', () => {
    const ctx = baseCtx({
      defaultProvider: 'gone',
      agents: [],
      modelFacts: { ...facts, providers: [pfacts('other', { isDefault: false }), pfacts('anthropic', { isDefault: true, defaultModel: 'sonnet' })] },
    })
    expect(effective('model', blank(), ctx)).toBe('anthropic::sonnet')
  })

  it('a chosen agent that names no model says nothing about the model either', () => {
    expect(effective('model', blank({ agentId: 'reviewer' }), baseCtx())).toBe('anthropic::sonnet')
    expect(effective('model', blank({ agentId: 'reviewer' }), baseCtx({ hasRepo: true }))).toBeNull()
  })
  it('a machine nobody chose is the picker’s default, and only counts while the picker is shown', () => {
    expect(effective('machine', blank(), baseCtx({ picker: picker(['local', 'beast'], 'local') }))).toBe('local')
    expect(effective('machine', blank(), baseCtx({ picker: picker(['local'], 'local') }))).toBe('local')
    expect(effective('machine', blank({ machine: 'beast' }), baseCtx({ picker: picker(['local'], 'local') }))).toBe('local')
    expect(effective('machine', blank({ machine: 'beast' }), baseCtx({ picker: picker(['local', 'beast'], 'local') }))).toBe('beast')
    expect(effective('machine', blank(), baseCtx())).toBeNull()
  })
  it('the repository is the address as typed', () => {
    expect(effective('repo', blank({ repo: A }), baseCtx())).toBe(A)
    expect(effective('repo', blank(), baseCtx())).toBe('')
  })
  it('"None" compares in the guess\'s own encoding, so guessing it changes nothing', () => {
    // A `none` guess is the page's "None" state. If `effective` said `null` here, a
    // guess of "None" on a page already showing "None" would look like a change,
    // be marked, and put a "guessed" marker on a field nobody changed.
    expect(effective('agent', blank({ noAgent: true }), baseCtx())).toBe(NONE_AGENT)
  })

  it('the context can carry "None" as well, and says the same thing', () => {
    expect(effective('agent', blank({ agentId: 'reviewer' }), baseCtx({ noAgent: true }))).toBe(NONE_AGENT)
  })
})

describe('clearing a guess', () => {
  it('restores the remembered repository and model', () => {
    const b: Baseline = { repo: A, model: { provider: 'anthropic', model: 'claude-sonnet-4' } }
    const v = blank({ repo: B, model: { provider: 'ollama', model: 'qwen3' } })
    expect(clearGuess('repo', v, b).repo).toBe(A)
    expect(clearGuess('model', v, b).model).toEqual({ provider: 'anthropic', model: 'claude-sonnet-4' })
  })

  it('clears to nothing where nothing was remembered (agent, machine)', () => {
    const v = blank({ agentId: 'reviewer', machine: 'beast' })
    expect(clearGuess('agent', v, {}).agentId).toBeNull()
    expect(clearGuess('machine', v, {}).machine).toBeNull()
  })

  it("a cleared agent is Seal's default, never None", () => {
    const v = blank({ agentId: 'reviewer', noAgent: true })
    expect(clearGuess('agent', v, { agent: null })).toEqual(blank())
    expect(clearGuess('agent', v, { agent: 'coder' }).agentId).toBe('coder')
  })
})
