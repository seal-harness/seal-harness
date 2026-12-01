import { fireEvent, render, screen } from '@testing-library/react'
import type { ProviderCard } from '../../core/api/setup'
import type { ConnectState } from '../../core/setup/flow'
import { ConnectResult } from './ConnectResult'

const card: ProviderCard = {
  id: 'ollama-cloud', label: 'Ollama Cloud', configured: true, isDefault: true, default_model: 'gemma4:31b',
  requires_base_url: false, requires_name: false, readiness: null, readiness_models: null,
}

const show = (state: ConnectState) =>
  render(<ConnectResult label="Ollama Cloud" card={card} state={state} name="ollama-cloud" onToVault={() => {}} onTestAgain={() => {}} />)

it('a checked key shows the model count and the response time, and its details hold no list of requests', () => {
  show({ phase: 'connected', saved: true, models: 38, verified: true, latencyMs: 212 })
  expect(screen.getByText('Connected to Ollama Cloud')).toBeVisible()
  expect(screen.getByText(/38 models available · 212 ms/)).toBeVisible()
  fireEvent.click(screen.getByRole('button', { name: /Technical details/ }))
  expect(screen.getByText('Response time: 212 ms')).toBeVisible()
  expect(document.body).not.toHaveTextContent(/POST|GET \//)
})

it('a key Seal did not send anywhere is "Saved, not checked", never connected or tested', () => {
  show({ phase: 'connected', saved: true, models: 1, verified: false, latencyMs: null })
  expect(screen.getByText('Saved, not checked')).toBeVisible()
  expect(document.body).not.toHaveTextContent(/Connected|tested|passed|\d+ ms/)
})
