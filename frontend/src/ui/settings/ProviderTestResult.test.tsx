import { render, screen } from '@testing-library/react'
import { ProviderTestResult } from './ProviderTestResult'

const passed = { ok: true, cause: null, models: 25, latencyMs: 120, modelNames: [] }

it('a key the provider really checked reads as connected, with its models and time', () => {
  render(<ProviderTestResult name="Ollama Cloud" keyless={false} state={{ phase: 'done' }} result={{ ...passed, verified: true }} />)
  expect(screen.getByText('Connected')).toBeVisible()
  expect(document.body).toHaveTextContent('25 models · 120 ms')
})

it('a key nothing checked is "Saved, not checked", never connected', () => {
  render(<ProviderTestResult name="Anthropic" keyless={false} state={{ phase: 'done' }} result={{ ...passed, verified: false, latencyMs: null }} />)
  expect(document.body).toHaveTextContent('Saved, not checked')
  expect(document.body).not.toHaveTextContent(/Connected|works|tested/)
})

it('a provider with no key says it answered, and claims nothing about a key', () => {
  render(<ProviderTestResult name="Ollama (local)" keyless state={{ phase: 'done' }} result={{ ...passed, verified: true }} />)
  expect(document.body).toHaveTextContent('Ollama (local) answered · 25 models')
  expect(document.body).not.toHaveTextContent(/key|Connected/)
})

it('while it runs it says only that it is checking', () => {
  render(<ProviderTestResult name="Ollama Cloud" keyless={false} state={{ phase: 'pending' }} result={null} />)
  expect(document.body).toHaveTextContent('Checking…')
  expect(document.body).not.toHaveTextContent(/key/)
})
