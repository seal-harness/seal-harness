import { fireEvent, render, screen } from '@testing-library/react'
import type { ProviderCard } from '../../core/api/setup'
import type { ConnectState } from '../../core/setup/flow'
import { ConnectResult } from './ConnectResult'

const card: ProviderCard = {
  id: 'ollama-cloud', label: 'Ollama Cloud', configured: true, isDefault: true, default_model: 'gemma4:31b',
  requires_base_url: false, requires_name: false, readiness: null, readiness_models: null,
}

const show = (state: ConnectState, onChooseModel: (m: string) => Promise<boolean> = () => Promise.resolve(true)) =>
  render(<ConnectResult label="Ollama Cloud" card={card} state={state} name="ollama-cloud" onToVault={() => {}} onTestAgain={() => {}} onChooseModel={onChooseModel} />)

it('a checked key shows the model count and the response time, and its details hold no list of requests', () => {
  show({ phase: 'connected', saved: true, models: 38, verified: true, latencyMs: 212, modelNames: [] })
  expect(screen.getByText('Connected to Ollama Cloud')).toBeVisible()
  expect(screen.getByText(/38 models available · 212 ms/)).toBeVisible()
  fireEvent.click(screen.getByRole('button', { name: /Technical details/ }))
  expect(screen.getByText('Response time: 212 ms')).toBeVisible()
  expect(document.body).not.toHaveTextContent(/POST|GET \//)
})

it('a key Seal did not send anywhere is "Saved, not checked", never connected or tested', () => {
  show({ phase: 'connected', saved: true, models: 1, verified: false, latencyMs: null, modelNames: [] })
  expect(screen.getByText('Saved, not checked')).toBeVisible()
  expect(document.body).not.toHaveTextContent(/Connected|tested|passed|\d+ ms/)
})

it('the default model can be chosen from the models the provider listed', async () => {
  const chosen: string[] = []
  show({ phase: 'connected', saved: true, models: 2, verified: true, latencyMs: 9, modelNames: ['gemma4:31b', 'qwen3-coder:480b'] },
    (m) => { chosen.push(m); return Promise.resolve(true) })
  const pick = screen.getByRole('combobox', { name: 'Model for new sessions' })
  expect(pick).toHaveValue('gemma4:31b')
  fireEvent.change(pick, { target: { value: 'qwen3-coder:480b' } })
  fireEvent.click(screen.getByRole('button', { name: 'Use this model' }))
  expect(chosen).toEqual(['qwen3-coder:480b'])
})

it('a local Ollama, which needs no key, claims nothing about a key', () => {
  render(<ConnectResult label="Ollama (local)" card={{ ...card, id: 'ollama', label: 'Ollama (local)' }} name="ollama" onToVault={() => {}} onTestAgain={() => {}}
    state={{ phase: 'connected', saved: true, models: 3, verified: true, latencyMs: 4, modelNames: [] }} />)
  fireEvent.click(screen.getByRole('button', { name: /Technical details/ }))
  expect(document.body).not.toHaveTextContent(/Key checked: yes|saved key/)
})
