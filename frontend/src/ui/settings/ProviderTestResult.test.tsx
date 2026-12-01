import { render, screen } from '@testing-library/react'
import { ProviderTestResult } from './ProviderTestResult'

const passed = { ok: true, cause: null, models: 25, latencyMs: 120, modelNames: [] }

it('a key the provider really checked reads as connected', () => {
  render(<ProviderTestResult state={{ phase: 'done' }} result={{ ...passed, verified: true }} />)
  expect(screen.getByText('Connected')).toBeVisible()
  expect(document.body).toHaveTextContent('25 models')
})

it('a key nothing checked is "Saved, not checked", never connected', () => {
  render(<ProviderTestResult state={{ phase: 'done' }} result={{ ...passed, verified: false, latencyMs: null }} />)
  expect(document.body).toHaveTextContent('Saved, not checked')
  expect(document.body).not.toHaveTextContent(/Connected|key works/)
})
