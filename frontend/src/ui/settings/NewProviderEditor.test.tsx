import { fireEvent, render, screen } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import type { Provider } from '../../core/api/providers'
import type { HttpRequest } from '../../core/ports'
import { createProvidersPage, OLLAMA_INSTANCE } from '../../core/settings/providers'
import { PortsProvider } from '../bind/core'
import { NewProviderEditor } from './NewProviderEditor'

const row = (name: string, extra: Partial<Provider> = {}): Provider => ({
  name, type: name, isDefault: false, defaultModel: null, models: [], baseUrl: null, auth: 'none',
  requiresBaseUrl: false, requiresName: false, readiness: null, readinessModels: null, listedModels: [], listedAt: null, ...extra,
})

function setup() {
  const fake = createFakePorts()
  fake.ports.http = (req: HttpRequest) => {
    if (req.method === 'GET') return Promise.resolve({ status: 200, body: [row('openai')] })
    return Promise.resolve({ status: 201, body: row('arrakis-ollama', { type: 'ollama' }) })
  }
  const page = createProvidersPage(fake.ports)
  render(<PortsProvider ports={fake.ports}><NewProviderEditor page={page} onTyped={() => {}} onCancel={() => {}} /></PortsProvider>)
  return { fake, page }
}

it('23a: choosing Ollama (another machine) renders Name, Address (non-/v1 placeholder) and Default model, and no API key field', () => {
  setup()
  fireEvent.change(screen.getByLabelText('Provider'), { target: { value: OLLAMA_INSTANCE } })
  expect(screen.getByLabelText('Name')).toBeVisible()
  const address = screen.getByLabelText('Address')
  expect(address).toHaveAttribute('placeholder', 'http://arrakis.local:11434')
  expect(screen.queryByLabelText('API key')).toBeNull()
  expect(screen.getByLabelText('Default model')).toBeVisible()
})

it('23a: switching to Ollama (another machine) clears a key typed for another provider', () => {
  setup()
  fireEvent.change(screen.getByLabelText('Provider'), { target: { value: 'openai-compatible' } })
  fireEvent.change(screen.getByLabelText('API key'), { target: { value: 'sk-stale' } })
  fireEvent.change(screen.getByLabelText('Provider'), { target: { value: OLLAMA_INSTANCE } })
  expect(screen.queryByLabelText('API key')).toBeNull()
  fireEvent.change(screen.getByLabelText('Provider'), { target: { value: 'openai-compatible' } })
  expect(screen.getByLabelText('API key')).toHaveValue('')
})

it('23a: the option reads Ollama (another machine), never the raw form value', () => {
  setup()
  const option = screen.getByRole('option', { name: 'Ollama (another machine)' })
  expect(option).toHaveValue(OLLAMA_INSTANCE)
})
