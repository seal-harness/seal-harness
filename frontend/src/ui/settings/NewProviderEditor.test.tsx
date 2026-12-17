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

it('23a: choosing Ollama (another machine) renders Name, Address (non-/v1 placeholder), API key and Default model', () => {
  setup()
  fireEvent.change(screen.getByLabelText('Provider'), { target: { value: OLLAMA_INSTANCE } })
  expect(screen.getByLabelText('Name')).toBeVisible()
  const address = screen.getByLabelText('Address')
  expect(address).toHaveAttribute('placeholder', 'http://arrakis.local:11434')
  expect(screen.getByLabelText('API key')).toBeVisible()
  expect(screen.getByLabelText('Default model')).toBeVisible()
  expect(document.body).toHaveTextContent('Leave it empty if your daemon needs none.')
})

it('23a: the option reads Ollama (another machine), never the raw form value', () => {
  setup()
  const option = screen.getByRole('option', { name: 'Ollama (another machine)' })
  expect(option).toHaveValue(OLLAMA_INSTANCE)
})
