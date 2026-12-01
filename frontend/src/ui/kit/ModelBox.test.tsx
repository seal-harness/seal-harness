import { fireEvent, render, screen } from '@testing-library/react'
import { useState } from 'react'
import type { ModelOption } from '../../core/sessions/choices'
import type { ModelFacts } from '../../core/sessions/modelBox'
import { ModelBox } from './ModelBox'

const facts: ModelFacts = {
  providers: [
    { name: 'ollama', isDefault: true, defaultModel: 'llama3.2', readiness: 'ready', readinessModels: 1 },
    { name: 'mockai', isDefault: false, defaultModel: 'mock-gpt', readiness: null, readinessModels: null },
  ],
  options: [{ provider: 'ollama', model: 'llama3.2' }, { provider: 'mockai', model: 'mock-gpt' }],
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
  return { box: screen.getByRole('combobox', { name: 'Model' }), seen }
}

it('lists the models grouped by provider, naming the default and the readiness', () => {
  const { box } = setup()
  expect(box).toHaveAttribute('placeholder', 'Default (llama3.2 · ollama)')
  fireEvent.focus(box)
  const list = screen.getByRole('listbox')
  expect(list).toHaveTextContent('ollama (default) (Ready · 1 Model)')
  expect(screen.getAllByRole('option').map((o) => o.textContent)).toEqual(['Default (llama3.2 · ollama)', 'llama3.2 · ollama default', 'mock-gpt · mockai default'])
})

it('takes any typed name; Enter uses it with the first provider', () => {
  const { box, seen } = setup()
  fireEvent.change(box, { target: { value: 'qwen3' } })
  fireEvent.keyDown(box, { key: 'Enter' })
  expect(seen).toEqual([{ provider: 'ollama', model: 'qwen3' }])
  expect(box).toHaveValue('qwen3 · ollama')
})

it('↓ and Enter pick from the list; Esc closes it', () => {
  const { box, seen } = setup()
  fireEvent.change(box, { target: { value: 'qwen3' } })
  fireEvent.keyDown(box, { key: 'ArrowDown' })
  fireEvent.keyDown(box, { key: 'ArrowDown' })
  fireEvent.keyDown(box, { key: 'Enter' })
  expect(seen).toEqual([{ provider: 'mockai', model: 'qwen3' }])
  fireEvent.keyDown(box, { key: 'ArrowDown' })
  expect(screen.getByRole('listbox')).toBeInTheDocument()
  fireEvent.keyDown(box, { key: 'Escape' })
  expect(screen.queryByRole('listbox')).toBeNull()
})

it('a click picks a model; an emptied box goes back to the default', () => {
  const { box, seen } = setup({ provider: 'mockai', model: 'mock-gpt' })
  expect(box).toHaveValue('mock-gpt · mockai')
  fireEvent.focus(box)
  fireEvent.mouseDown(screen.getByRole('option', { name: /^llama3\.2 · ollama/ }))
  fireEvent.change(box, { target: { value: '' } })
  fireEvent.blur(box)
  expect(seen).toEqual([{ provider: 'ollama', model: 'llama3.2' }, null])
  expect(box).toHaveValue('')
})

it('says the models are loading while its lists load, and nothing there can be picked', () => {
  render(<ModelBox facts={{ ...facts, providers: [], options: [], loading: true }} value={null} onChange={() => undefined} />)
  fireEvent.focus(screen.getByRole('combobox', { name: 'Model' }))
  const loading = screen.getByRole('option', { name: 'Loading models…' })
  expect(loading).toHaveAttribute('aria-disabled', 'true')
})
