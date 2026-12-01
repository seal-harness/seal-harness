import { fireEvent, render, screen } from '@testing-library/react'
import { ModelTags } from './ModelTags'

it('Add model with an empty field says what to do instead of doing nothing', () => {
  const changes: string[][] = []
  render(<ModelTags models={[]} onChange={(m) => changes.push(m)} />)
  expect(screen.getByRole('textbox', { name: 'Model to add' })).toHaveAttribute('placeholder', 'Model name')
  fireEvent.click(screen.getByRole('button', { name: 'Add model' }))
  expect(changes).toEqual([])
  expect(document.body).toHaveTextContent('Type a model name in the field first')
})

it('offers the listed models not yet added, and adds one picked from them', () => {
  const changes: string[][] = []
  render(<ModelTags models={['a']} listed={['a', 'b', 'c']} onChange={(m) => changes.push(m)} />)
  const options = [...document.querySelectorAll('#prListedModels option')].map((o) => o.getAttribute('value'))
  expect(options).toEqual(['b', 'c'])
  fireEvent.change(screen.getByRole('combobox', { name: 'Model to add' }), { target: { value: 'c' } })
  fireEvent.click(screen.getByRole('button', { name: 'Add model' }))
  expect(changes).toEqual([['a', 'c']])
})

it('several names typed or pasted at once are added each as its own model', () => {
  const changes: string[][] = []
  render(<ModelTags models={['a']} onChange={(m) => changes.push(m)} />)
  const field = screen.getByRole('textbox', { name: 'Model to add' })
  fireEvent.paste(field, { clipboardData: { getData: () => 'b\nc\r\nd' } })
  expect(field).toHaveValue('b, c, d')
  fireEvent.change(field, { target: { value: 'b, c, d, a' } })
  fireEvent.keyDown(field, { key: 'Enter' })
  expect(changes).toEqual([['a', 'b', 'c', 'd']])
})
