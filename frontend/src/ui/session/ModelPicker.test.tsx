import { fireEvent, render, screen } from '@testing-library/react'
import type { ModelOption } from '../../core/sessions/choices'
import { ModelSelects } from './ModelPicker'

const options: ModelOption[] = [
  { provider: 'ollama', model: 'llama3.2' }, { provider: 'ollama', model: 'qwen3' },
  { provider: 'mockai', model: 'mock-gpt' }, { provider: 'mockai', model: 'mock-gpt-mini' },
]

function setup(current: ModelOption = { provider: 'ollama', model: 'qwen3' }) {
  const picked: ModelOption[] = []
  render(<ModelSelects options={options} current={current} onPick={(m) => picked.push(m)} />)
  return {
    provider: screen.getByRole('combobox', { name: 'Provider' }) as HTMLSelectElement,
    model: screen.getByRole('combobox', { name: 'Model' }) as HTMLSelectElement,
    picked,
  }
}

const texts = (s: HTMLSelectElement) => Array.from(s.options).map((o) => o.textContent)

it('picks the provider and the model in two lists, the model list holding only that provider\'s models', () => {
  const { provider, model } = setup()
  expect(provider).toHaveValue('ollama')
  expect(texts(provider)).toEqual(['ollama', 'mockai'])
  expect(model).toHaveValue('qwen3')
  expect(texts(model)).toEqual(['llama3.2', 'qwen3'])
})

it('a model change keeps the provider', () => {
  const { model, picked } = setup()
  fireEvent.change(model, { target: { value: 'llama3.2' } })
  expect(picked).toEqual([{ provider: 'ollama', model: 'llama3.2' }])
})

it("a provider change picks that provider's first model, its default", () => {
  const { provider, picked } = setup()
  fireEvent.change(provider, { target: { value: 'mockai' } })
  expect(picked).toEqual([{ provider: 'mockai', model: 'mock-gpt' }])
})
