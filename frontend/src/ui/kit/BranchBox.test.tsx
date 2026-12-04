import { fireEvent, render, screen } from '@testing-library/react'
import { useState } from 'react'
import type { BranchList } from '../../core/sessions/branches'
import { BranchBox } from './BranchBox'

const ready: BranchList = { phase: 'ready', branches: ['dev', 'feature/x', 'main'], defaultBranch: 'main', truncated: false }

function setup(list: BranchList = ready, start = '', disabled = false) {
  const seen: string[] = []
  function Host() {
    const [v, setV] = useState(start)
    return <BranchBox list={list} value={v} onChange={(b) => { seen.push(b); setV(b) }} disabled={disabled} />
  }
  render(<Host />)
  return { box: screen.getByRole('combobox', { name: 'Branch' }), seen }
}

const options = () => screen.getAllByRole('option').map((o) => o.textContent)

it('a click opens the list: the default branch by name, then every branch', () => {
  const { box } = setup()
  expect(box).toHaveAttribute('placeholder', 'Default (main)')
  fireEvent.click(box)
  expect(screen.getByRole('listbox', { name: 'Branches' })).toBeInTheDocument()
  expect(options()).toEqual(['Default (main)', 'dev', 'feature/x', 'main'])
  expect(screen.getByRole('option', { name: 'Default (main)' })).toHaveAttribute('aria-selected', 'true')
})

it('picking a branch chooses it; picking the default clears it', () => {
  const { box, seen } = setup()
  fireEvent.focus(box)
  fireEvent.mouseDown(screen.getByRole('option', { name: 'feature/x' }))
  expect(box).toHaveValue('feature/x')
  expect(screen.queryByRole('listbox')).toBeNull()
  fireEvent.focus(box)
  // The box showing the choice still lists every branch.
  expect(options()).toHaveLength(4)
  fireEvent.mouseDown(screen.getByRole('option', { name: 'Default (main)' }))
  expect(seen).toEqual(['feature/x', ''])
  expect(box).toHaveValue('')
})

it('typing narrows the list and any name Seal takes can be used as typed', () => {
  const { box, seen } = setup()
  fireEvent.change(box, { target: { value: 'topic' } })
  expect(options()).toEqual(['Default (main)', 'topic'])
  fireEvent.keyDown(box, { key: 'ArrowDown' })
  fireEvent.keyDown(box, { key: 'ArrowDown' })
  fireEvent.keyDown(box, { key: 'Enter' })
  expect(seen[seen.length - 1]).toBe('topic')
  expect(box).toHaveValue('topic')
})

it('while loading it says so and still takes typing', () => {
  const { box, seen } = setup({ phase: 'loading' })
  expect(box).toHaveAttribute('aria-busy', 'true')
  expect(box).toHaveAttribute('placeholder', 'Default')
  fireEvent.change(box, { target: { value: 'dev' } })
  expect(seen).toEqual(['dev'])
  expect(screen.getByText('Loading branches…')).toBeInTheDocument()
})

it('a failed listing shows why in the list', () => {
  const { box } = setup({ phase: 'failed', cause: null })
  fireEvent.click(box)
  expect(screen.getByText("Seal couldn't list the branches. You can still type a name.")).toBeInTheDocument()
})

it('Esc closes the list', () => {
  const { box } = setup()
  fireEvent.click(box)
  fireEvent.keyDown(box, { key: 'Escape' })
  expect(screen.queryByRole('listbox')).toBeNull()
})

it('a disabled box opens nothing and takes no typing', () => {
  const { box } = setup(ready, '', true)
  fireEvent.click(box)
  expect(screen.queryByRole('listbox')).toBeNull()
  expect(box).toHaveAttribute('readonly')
})
