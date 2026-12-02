import { fireEvent, render, screen, within } from '@testing-library/react'
import { useState } from 'react'
import type { ModelOption } from '../../core/sessions/choices'
import type { ModelFacts } from '../../core/sessions/modelBox'
import { ModelBox } from './ModelBox'

const facts: ModelFacts = {
  providers: [
    { name: 'ollama', isDefault: true, defaultModel: 'llama3.2', readiness: 'ready', readinessModels: 1 },
    { name: 'mockai', isDefault: false, defaultModel: 'mock-gpt', readiness: null, readinessModels: null },
  ],
  options: [{ provider: 'ollama', model: 'llama3.2' }, { provider: 'ollama', model: 'qwen3' }, { provider: 'mockai', model: 'mock-gpt' }],
  typedBefore: [],
  defaultText: 'Default (llama3.2 · ollama)',
}

function setup(start: ModelOption | null = null) {
  const seen: (ModelOption | null)[] = []
  function Host() {
    const [v, setV] = useState(start)
    return <ModelBox facts={facts} value={v} onChange={(m) => { seen.push(m); setV(m) }} />
  }
  render(<Host />)
  return { provider: screen.getByRole('combobox', { name: 'Provider' }), box: screen.getByRole('combobox', { name: 'Model' }), seen }
}

it('has a Provider list, Default first, naming the default and the readiness; Default leaves the model box off', () => {
  const { provider, box } = setup()
  expect(provider).toHaveValue('')
  expect(Array.from((provider as HTMLSelectElement).options).map((o) => o.textContent)).toEqual(['Default (llama3.2 · ollama)', 'ollama (default) (Ready · 1 Model)', 'mockai'])
  expect(box).toBeDisabled()
})

it("lists only the chosen provider's models, marking its default", () => {
  setup({ provider: 'ollama', model: 'llama3.2' })
  fireEvent.focus(screen.getByRole('combobox', { name: 'Model' }))
  expect(within(screen.getByRole('listbox')).getAllByRole('option').map((o) => o.textContent)).toEqual(['llama3.2 default', 'qwen3'])
})

it("a provider change starts on that provider's default model; Default goes back to null", () => {
  const { provider, box, seen } = setup({ provider: 'ollama', model: 'qwen3' })
  expect(box).toHaveValue('qwen3')
  fireEvent.change(provider, { target: { value: 'mockai' } })
  expect(box).toHaveValue('mock-gpt')
  fireEvent.change(provider, { target: { value: '' } })
  expect(seen).toEqual([{ provider: 'mockai', model: 'mock-gpt' }, null])
  expect(box).toBeDisabled()
})

it('takes any typed name with the chosen provider', () => {
  const { provider, box, seen } = setup()
  fireEvent.change(provider, { target: { value: 'mockai' } })
  fireEvent.change(box, { target: { value: 'qwen3' } })
  fireEvent.keyDown(box, { key: 'Enter' })
  expect(seen).toEqual([{ provider: 'mockai', model: 'mock-gpt' }, { provider: 'mockai', model: 'qwen3' }])
  expect(box).toHaveValue('qwen3')
})

it('↓ and Enter pick from the list; Esc closes it; a click picks too', () => {
  const { box, seen } = setup({ provider: 'ollama', model: 'llama3.2' })
  fireEvent.focus(box)
  fireEvent.keyDown(box, { key: 'ArrowDown' })
  fireEvent.keyDown(box, { key: 'ArrowDown' })
  fireEvent.keyDown(box, { key: 'Enter' })
  expect(seen).toEqual([{ provider: 'ollama', model: 'qwen3' }])
  fireEvent.keyDown(box, { key: 'ArrowDown' })
  expect(screen.getByRole('listbox')).toBeInTheDocument()
  fireEvent.keyDown(box, { key: 'Escape' })
  expect(screen.queryByRole('listbox')).toBeNull()
  fireEvent.focus(box)
  fireEvent.mouseDown(screen.getByRole('option', { name: /^llama3\.2/ }))
  expect(seen[seen.length - 1]).toEqual({ provider: 'ollama', model: 'llama3.2' })
})

it('says the models are loading while its lists load, and nothing there can be picked', () => {
  render(<ModelBox facts={{ ...facts, options: [], loading: true }} value={{ provider: 'ollama', model: 'x' }} onChange={() => undefined} />)
  fireEvent.focus(screen.getByRole('combobox', { name: 'Model' }))
  const loading = screen.getByRole('option', { name: 'Loading models…' })
  expect(loading).toHaveAttribute('aria-disabled', 'true')
})
