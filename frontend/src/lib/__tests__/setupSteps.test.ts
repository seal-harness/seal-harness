import { describe, it, expect } from 'vitest'
import {
  barActions,
  firstIncompleteStepIndex,
  parseSetupState,
  resolveRail,
  setupStepRegistry,
  actionLabel,
  type ProviderCard,
  type SetupState,
  type SetupStep,
} from '../setupSteps'
import { providerLabel } from '../providerLabels'

const wireSteps: SetupStep[] = [
  {
    id: 'vault',
    required: true,
    status: 'pending',
    detail: 'Create an encrypted vault for API keys and tokens.',
    actions: ['create'],
  },
  {
    id: 'provider',
    required: true,
    status: 'pending',
    detail: 'Add an LLM provider.',
    actions: ['configure'],
  },
]

const wireProviders: ProviderCard[] = [
  {
    id: 'anthropic',
    label: 'Anthropic',
    configured: false,
    isDefault: false,
    default_model: null,
    requires_base_url: false,
    requires_name: false,
  },
]

const wire = { required_complete: false, steps: wireSteps, providers: wireProviders }

/** The two required fixture steps, for a test that builds its own step list. */
function requiredSteps(): [SetupStep, SetupStep] {
  const [vault, provider] = wireSteps
  if (vault === undefined || provider === undefined) throw new Error('fixtures must define both required steps')
  return [vault, provider]
}

function state(overrides: Partial<SetupState> = {}): SetupState {
  return {
    required_complete: false,
    steps: wireSteps.map((s) => ({ ...s })),
    providers: wireProviders.map((p) => ({ ...p })),
    ...overrides,
  }
}

describe('parseSetupState', () => {
  it('accepts the wire shape', () => {
    const parsed = parseSetupState(wire)
    expect(parsed).not.toBeNull()
    if (parsed === null) return
    expect(parsed.steps.map((s) => s.id)).toEqual(['vault', 'provider'])
    expect(parsed.steps[0]?.status).toBe('pending')
    expect(parsed.providers[0]?.label).toBe('Anthropic')
    // The server decides which providers need an endpoint; the wizard obeys.
    expect(parsed.providers[0]?.requires_base_url).toBe(false)
    expect(parsed.unknownStatuses).toEqual([])
  })

  it('treats an unknown status as pending and flags it', () => {
    const parsed = parseSetupState({
      ...wire,
      steps: [{ ...wireSteps[0], status: 'waiting-for-godot' }, wireSteps[1]],
    })
    expect(parsed).not.toBeNull()
    if (parsed === null) return
    // Fail closed: an unrecognised status can never make a required step ready.
    expect(parsed.steps[0]?.status).toBe('pending')
    expect(parsed.unknownStatuses).toEqual(['waiting-for-godot'])
  })

  // Test 41: the destructure whitelist would otherwise silently drop the new
  // fields, and every card would render as if the server had sent nothing.
  it('preserves readiness and readiness_models (test 41)', () => {
    const parsed = parseSetupState({
      ...wire,
      providers: [
        {
          id: 'ollama', label: 'Ollama', configured: true, isDefault: false,
          default_model: 'llama3.2', requires_base_url: false, requires_name: false,
          readiness: 'ready', readiness_models: 3,
        },
      ],
    })
    expect(parsed?.providers[0]?.readiness).toBe('ready')
    expect(parsed?.providers[0]?.readiness_models).toBe(3)
  })

  it('preserves a readiness state with no count', () => {
    const parsed = parseSetupState({
      ...wire,
      providers: [
        { id: 'ollama', label: 'Ollama', configured: true, isDefault: false, default_model: null, readiness: 'not-running' },
      ],
    })
    expect(parsed?.providers[0]?.readiness).toBe('not-running')
    expect(parsed?.providers[0]?.readiness_models).toBeUndefined()
  })

  it('omits readiness entirely for a non-Ollama card (the absent-field fallback)', () => {
    const parsed = parseSetupState(wire)
    expect(parsed?.providers[0]?.readiness).toBeUndefined()
  })

  it('drops an unrecognised readiness value rather than passing it through', () => {
    const parsed = parseSetupState({
      ...wire,
      providers: [
        { id: 'ollama', label: 'Ollama', configured: true, isDefault: false, default_model: null, readiness: 'sentient' },
      ],
    })
    expect(parsed?.providers[0]?.readiness).toBeUndefined()
  })

  it('rejects a malformed payload', () => {
    expect(parseSetupState(null)).toBeNull()
    expect(parseSetupState('nope')).toBeNull()
    expect(parseSetupState({ steps: [], providers: [] })).toBeNull()
    expect(parseSetupState({ ...wire, steps: [{ id: 'vault' }] })).toBeNull()
    expect(parseSetupState({ ...wire, providers: [{ id: 'x' }] })).toBeNull()
    // An absent `requires_base_url` is `false`, not a parse failure: the field
    // is additive on the wire.
    const legacy = parseSetupState({
      ...wire,
      providers: [{ id: 'anthropic', label: 'Anthropic', configured: false, isDefault: false, default_model: null }],
    })
    expect(legacy?.providers[0]?.requires_base_url).toBe(false)
  })
})

describe('firstIncompleteStepIndex', () => {
  it('returns null when everything is ready', () => {
    const ready = state({
      required_complete: true,
      steps: wireSteps.map((s) => ({ ...s, status: 'ready' as const })),
    })
    expect(firstIncompleteStepIndex(ready)).toBeNull()
  })

  it('returns the first pending step', () => {
    const partial = state({
      steps: [{ ...wireSteps[0], status: 'ready' } as SetupStep, wireSteps[1] as SetupStep],
    })
    expect(firstIncompleteStepIndex(partial)).toBe(1)
    expect(firstIncompleteStepIndex(state())).toBe(0)
  })

  // The optional repository step (`required: false`) is a step this build has
  // no page for. Resting the pointer on it shows a "finish it in the terminal"
  // card that cannot finish, so a non-required step that is not done is
  // skipped — the operator never sees a step this app cannot render.
  it('skips an optional step that is not done', () => {
    const [vault, provider] = requiredSteps()
    const optional: SetupStep = { ...provider, id: 'repository', required: false, status: 'pending' }
    const done = state({
      required_complete: true,
      steps: [
        { ...vault, status: 'ready' },
        { ...provider, status: 'ready' },
        optional,
      ],
    })
    expect(firstIncompleteStepIndex(done)).toBeNull()
  })

  it('still returns a required step that comes after an optional one', () => {
    const [vault, provider] = requiredSteps()
    const optional: SetupStep = { ...provider, id: 'repository', required: false, status: 'pending' }
    const mixed = state({
      steps: [optional, { ...vault, status: 'ready' }, provider],
    })
    expect(firstIncompleteStepIndex(mixed)).toBe(2)
  })
})

describe('resolveRail', () => {
  it('renders a generic card for an unregistered server step', () => {
    const extra: SetupStep = {
      id: 'chat_channels',
      required: false,
      status: 'pending',
      detail: 'Connect Telegram or Signal.',
      actions: ['configure'],
    }
    const rail = resolveRail(state({ steps: [...wireSteps, extra] }))
    expect(rail.map((entry) => entry.id)).toEqual(['vault', 'provider', 'chat_channels'])
    const last = rail[2]
    expect(last).toBeDefined()
    expect(last?.registered).toBe(false)
    expect(last?.title).toBe('Chat channels')
    expect(last?.step.required).toBe(false)
  })

  it('the registry order is vault then provider', () => {
    expect(setupStepRegistry.map((def) => def.id)).toEqual(['vault', 'provider'])
  })
})

describe('action bar', () => {
  it('unknown action verbs render no bar button', () => {
    expect(actionLabel('frobnicate')).toBeNull()
    const step: SetupStep = { ...wireSteps[0], actions: ['recheck', 'frobnicate', 'configure', 'create'] } as SetupStep
    expect(barActions(step)).toEqual(['recheck'])
  })
})

describe('providerLabels', () => {
  it('falls back to the raw id for an unknown provider', () => {
    expect(providerLabel('anthropic')).toBe('Anthropic')
    expect(providerLabel('mistral')).toBe('mistral')
    expect(providerLabel('')).toBe('Unknown provider')
  })
})
