import { fireEvent, render, screen } from '@testing-library/react'
import { useState } from 'react'
import type { RepoFacts } from '../../core/sessions/repo'
import { RepoBox } from './RepoBox'

const facts: RepoFacts = {
  registered: [
    { id: 'seal-harness', url: 'https://github.com/o/seal-harness.git' },
    { id: 'docs', url: 'https://github.com/o/docs.git' },
  ],
  history: ['git://127.0.0.1:9418/e2e-repo'],
}

function setup(start = '', f: RepoFacts = facts) {
  const seen: string[] = []
  function Host() {
    const [v, setV] = useState(start)
    return <RepoBox facts={f} value={v} onChange={(u) => { seen.push(u); setV(u) }} />
  }
  render(<Host />)
  return { box: screen.getByRole('combobox', { name: 'Repository' }), seen }
}

const options = () => screen.getAllByRole('option').map((o) => o.textContent)

it('a click opens the list: no repository, the repositories from Settings by name and where they live, then the ones used before', () => {
  const { box } = setup()
  expect(box).toHaveAttribute('placeholder', 'No repository')
  expect(box).toHaveAttribute('aria-expanded', 'false')
  fireEvent.click(box)
  expect(box).toHaveAttribute('aria-expanded', 'true')
  expect(screen.getByRole('listbox', { name: 'Repositories' })).toBeInTheDocument()
  expect(options()).toEqual([
    'No repository',
    'seal-harness github.com/o/seal-harness',
    'docs github.com/o/docs',
    'git://127.0.0.1:9418/e2e-repo',
  ])
})

it('picking a repository by name chooses its address and shows its name', () => {
  const { box, seen } = setup()
  fireEvent.focus(box)
  fireEvent.mouseDown(screen.getByRole('option', { name: /docs/ }))
  expect(seen).toEqual(['https://github.com/o/docs.git'])
  expect(box).toHaveValue('docs')
  expect(screen.queryByRole('listbox')).toBeNull()
})

it('a repository chosen before still offers all the others, and No repository', () => {
  const { box, seen } = setup('https://github.com/o/seal-harness.git')
  expect(box).toHaveValue('seal-harness')
  fireEvent.focus(box)
  expect(options()).toHaveLength(4)
  expect(screen.getByRole('option', { name: /seal-harness/ })).toHaveAttribute('aria-selected', 'true')
  fireEvent.mouseDown(screen.getByRole('option', { name: 'No repository' }))
  expect(seen).toEqual([''])
  expect(box).toHaveValue('')
})

it('takes a typed address as it is typed, and offers it in the list', () => {
  const { box, seen } = setup()
  fireEvent.change(box, { target: { value: 'git://h/other' } })
  expect(seen.slice(-1)).toEqual(['git://h/other'])
  expect(screen.getByRole('option', { name: 'git://h/other' })).toBeInTheDocument()
  fireEvent.keyDown(box, { key: 'Enter' })
  expect(box).toHaveValue('git://h/other')
})

it('↓ and Enter pick from the list; Esc closes it', () => {
  const { box, seen } = setup()
  fireEvent.keyDown(box, { key: 'ArrowDown' })
  fireEvent.keyDown(box, { key: 'ArrowDown' })
  expect(box).toHaveAttribute('aria-activedescendant')
  fireEvent.keyDown(box, { key: 'Enter' })
  expect(seen).toEqual(['https://github.com/o/seal-harness.git'])
  fireEvent.keyDown(box, { key: 'ArrowDown' })
  expect(screen.getByRole('listbox')).toBeInTheDocument()
  fireEvent.keyDown(box, { key: 'Escape' })
  expect(screen.queryByRole('listbox')).toBeNull()
})

it('the chevron opens the list too', () => {
  setup()
  fireEvent.mouseDown(screen.getByRole('button', { name: 'Show repositories' }))
  expect(screen.getByRole('listbox')).toBeInTheDocument()
})

it("says so when the repositories from Settings couldn't be listed", () => {
  const { box } = setup('', { registered: [], history: [], failed: true })
  fireEvent.focus(box)
  expect(screen.getByRole('listbox')).toHaveTextContent("Seal couldn't list the repositories from Settings.")
})
