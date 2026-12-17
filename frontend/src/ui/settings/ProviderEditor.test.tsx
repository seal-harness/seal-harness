import { fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import type { Provider } from '../../core/api/providers'
import { createFakePorts } from '../../core/connection/fakePorts'
import type { HttpRequest } from '../../core/ports'
import { createProvidersPage } from '../../core/settings/providers'
import { PortsProvider } from '../bind/core'
import { ProviderEditor } from './ProviderEditor'

const inst: Provider = {
  name: 'arrakis-ollama', type: 'ollama', isDefault: false, defaultModel: 'qwen4', models: [],
  baseUrl: 'https://arrakis.local', auth: 'keyless', requiresBaseUrl: true, requiresName: true,
  readiness: 'ready', readinessModels: 1, listedModels: [], listedAt: null,
}
const builtIn: Provider = {
  name: 'ollama', type: 'ollama', isDefault: false, defaultModel: 'qwen4', models: [],
  baseUrl: null, auth: 'keyless', requiresBaseUrl: false, requiresName: false,
  readiness: 'ready', readinessModels: 1, listedModels: [], listedAt: null,
}

function setup(p: Provider) {
  const fake = createFakePorts()
  fake.ports.http = (req: HttpRequest) => {
    if (req.method === 'GET') return Promise.resolve({ status: 200, body: [p] })
    if (req.method === 'POST' && req.path.endsWith('/test')) {
      return Promise.resolve({ status: 200, body: { ok: true, cause: null, models: 3, verified: true, latencyMs: 10, modelNames: [] } })
    }
    return Promise.resolve({ status: 200, body: p })
  }
  const page = createProvidersPage(fake.ports)
  render(<PortsProvider ports={fake.ports}><ProviderEditor provider={p} page={page} onTyped={() => {}} /></PortsProvider>)
  return { fake, page }
}

it('23b: an Ollama instance says "This Ollama needs no key." — not "on this machine"', () => {
  setup(inst)
  expect(document.body).toHaveTextContent('This Ollama needs no key.')
  expect(document.body).not.toHaveTextContent('on this machine')
})

it('23b: the instance editor Address field carries the non-/v1 placeholder and the Ollama hint', () => {
  setup(inst)
  const address = screen.getByLabelText('Address')
  expect(address).toHaveAttribute('placeholder', 'http://arrakis.local:11434')
  expect(screen.getByText('Where Ollama answers.')).toBeVisible()
})

it('23c: the instance\'s destructive button reads Remove provider, its dialog is Remove {name}?, and its settings are removed too', async () => {
  const { page } = setup(inst)
  page.selection.choose({ kind: 'item', id: 'arrakis-ollama' })
  const btn = screen.getByRole('button', { name: 'Remove provider' })
  expect(btn).toBeVisible()
  fireEvent.click(btn)
  expect(screen.getByRole('dialog')).toHaveTextContent('Remove arrakis-ollama?')
  expect(screen.getByRole('dialog')).toHaveTextContent('and its settings')
  // confirming takes the REMOVE path (page.remove), which clears the selection
  // — the reset path would leave it dangling on a provider that is gone
  const dialog = screen.getByRole('dialog')
  fireEvent.click(within(dialog).getByRole('button', { name: 'Remove provider' }))
  await waitFor(() => expect(page.selection.get().kind).toBe('none'))
})

it('23d: the built-in ollama keeps its keyless sentence and its Reset to defaults dialog', () => {
  setup(builtIn)
  expect(document.body).toHaveTextContent('Ollama on this machine needs no key.')
  const btn = screen.getByRole('button', { name: 'Reset to defaults' })
  fireEvent.click(btn)
  expect(screen.getByRole('dialog')).toHaveTextContent('Reset Ollama (local)?')
  expect(screen.getByRole('dialog')).toHaveTextContent('uses Ollama on this machine')
})

it('23d: an instance\'s Test connection result still renders "{name} answered · N"', async () => {
  setup(inst)
  fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
  expect(await screen.findByText(/arrakis-ollama answered · 3/)).toBeVisible()
})
