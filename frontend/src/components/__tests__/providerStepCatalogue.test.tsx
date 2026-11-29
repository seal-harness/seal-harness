import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { render, screen, fireEvent, cleanup, waitFor } from '@testing-library/react'
import { ProviderStep } from '../setup/ProviderStep'
import type { ProviderCard, SetupStep } from '../../lib/setupSteps'

/**
 * The model picker in the setup wizard.
 *
 * Three catalogue states must stay distinguishable, because collapsing them is
 * how the UI ends up asserting something it has not observed:
 *
 *   - a fetch that SUCCEEDED with models  -> a searchable picker
 *   - a fetch that SUCCEEDED but is empty -> "reported no models", still typable
 *   - a fetch that FAILED                 -> the failure, not "no models"
 *
 * And the branch that was missing entirely: an already-configured provider
 * (a keyless local Ollama is configured from config alone) must still offer a
 * model choice.
 */

function card(overrides: Partial<ProviderCard> = {}): ProviderCard {
  return {
    id: 'anthropic',
    label: 'Anthropic',
    configured: false,
    isDefault: false,
    default_model: null,
    requires_base_url: false,
    requires_name: false,
    ...overrides,
  }
}

function step(overrides: Partial<SetupStep> = {}): SetupStep {
  return {
    id: 'provider',
    required: true,
    status: 'pending',
    detail: null,
    actions: ['configure'],
    ...overrides,
  }
}

const fetchMock = vi.fn()

beforeEach(() => {
  fetchMock.mockReset()
  vi.stubGlobal('fetch', fetchMock)
})

afterEach(() => {
  cleanup()
  vi.unstubAllGlobals()
})

function jsonResponse(status: number, body: unknown) {
  return { status, ok: status >= 200 && status < 300, json: async () => body } as Response
}

/** Answer the catalogue GET with a model list, and everything else with `{}`. */
function catalogueReturns(body: unknown, status = 200) {
  fetchMock.mockImplementation((url: string) => {
    if (typeof url === 'string' && url.includes('/models')) {
      return Promise.resolve(jsonResponse(status, body))
    }
    return Promise.resolve(jsonResponse(200, {}))
  })
}

const CLOUD = card({
  id: 'ollama-cloud',
  label: 'Ollama Cloud',
  configured: false,
  readiness: 'cloud',
  default_model: 'gemma4:31b',
})
const LOCAL_CONFIGURED = card({
  id: 'ollama',
  label: 'Ollama',
  configured: true,
  readiness: 'ready',
  default_model: 'llama3.2',
})

describe('ProviderStep — Ollama Cloud model picker', () => {
  it('fetches the catalogue before any key is saved', async () => {
    catalogueReturns([{ name: 'gemma4:31b', contextWindow: 0 }])
    render(<ProviderStep step={step()} providers={[CLOUD]} onDone={() => {}} />)

    await waitFor(() =>
      expect(
        fetchMock.mock.calls.some(
          (c) => typeof c[0] === 'string' && c[0].includes('/api/providers/ollama-cloud/models'),
        ),
      ).toBe(true),
    )
  })

  it('offers the fetched models as suggestions', async () => {
    catalogueReturns([
      { name: 'gemma4:31b', contextWindow: 0 },
      { name: 'kimi-k3', contextWindow: 0 },
    ])
    const { container } = render(<ProviderStep step={step()} providers={[CLOUD]} onDone={() => {}} />)

    // The combobox replaces the plain input only once the catalogue lands, so
    // wait for the picker's own hint before touching the field.
    await waitFor(() =>
      expect(screen.getByText(/Search the available models/i)).toBeInTheDocument(),
    )
    const input = container.querySelector('#setup-provider-default-model') as HTMLInputElement
    fireEvent.change(input, { target: { value: 'gem' } })

    const list = await screen.findByTestId('provider-default-model-list')
    expect(list).toHaveTextContent('gemma4:31b')
  })

  it('reports an empty catalogue as empty, and stays typable', async () => {
    catalogueReturns([])
    const { container } = render(<ProviderStep step={step()} providers={[CLOUD]} onDone={() => {}} />)

    await waitFor(() =>
      expect(screen.getByText(/reported no models/i)).toBeInTheDocument(),
    )
    // Still usable: an empty list must never block a typed id.
    expect(container.querySelector('#setup-provider-default-model')).toBeEnabled()
  })

  it('reports a FAILED fetch as a failure, never as "no models"', async () => {
    catalogueReturns({ error: 'Ollama Cloud is unreachable' }, 502)
    render(<ProviderStep step={step()} providers={[CLOUD]} onDone={() => {}} />)

    await waitFor(() =>
      expect(screen.getByText(/Ollama Cloud is unreachable/i)).toBeInTheDocument(),
    )
    expect(screen.queryByText(/reported no models/i)).not.toBeInTheDocument()
  })

  it('does not fetch a catalogue for a provider that has none', async () => {
    const { container } = render(
      <ProviderStep
        step={step()}
        providers={[card({ id: 'anthropic', label: 'Anthropic', configured: false })]}
        onDone={() => {}}
      />,
    )
    await waitFor(() => expect(fetchMock).not.toHaveBeenCalled())
    // Anthropic keeps the plain input.
    expect(container.querySelector('#setup-provider-default-model')).not.toBeNull()
  })
})

describe('ProviderStep — already-configured local Ollama', () => {
  it('offers a model choice where it used to render no fields at all', async () => {
    catalogueReturns([{ name: 'llama3.2', contextWindow: 0 }])
    const { container } = render(<ProviderStep step={step()} providers={[LOCAL_CONFIGURED]} onDone={() => {}} />)

    // The bug: this branch used to render only "Use Ollama" + "Test connection",
    // with no way to choose a model.
    await waitFor(() =>
      expect(container.querySelector('#setup-provider-default-model')).not.toBeNull(),
    )
  })

  it('still offers no API-key field for a keyless local provider', () => {
    catalogueReturns([])
    render(<ProviderStep step={step()} providers={[LOCAL_CONFIGURED]} onDone={() => {}} />)
    expect(screen.queryByTestId('provider-api-key-input')).not.toBeInTheDocument()
  })

  it('seeds the field with the configured default model', async () => {
    catalogueReturns([{ name: 'llama3.2', contextWindow: 0 }])
    const { container } = render(<ProviderStep step={step()} providers={[LOCAL_CONFIGURED]} onDone={() => {}} />)
    const input = await waitFor(() => {
      const el = container.querySelector('#setup-provider-default-model') as HTMLInputElement | null
      expect(el).not.toBeNull()
      return el as HTMLInputElement
    })
    expect(input.value).toBe('llama3.2')
  })
})
