import { render, screen } from '@testing-library/react'
import { ListColumn } from './states'

const make = <button type="button">New thing</button>

it('a list that failed to load shows neither a count nor a create button', () => {
  render(<ListColumn title="Things" noun="Things" state={{ phase: 'failed', hasData: false }} count={0} action={make}><p>empty</p></ListColumn>)
  expect(screen.getByText('List not loaded')).toBeInTheDocument()
  expect(screen.queryByRole('button', { name: 'New thing' })).toBeNull()
  expect(screen.queryByText('0')).toBeNull()
  expect(screen.queryByText('empty')).toBeNull()
})

it('a loaded list shows its count, its button and its rows', () => {
  render(<ListColumn title="Things" noun="Things" state={{ phase: 'ready', hasData: true }} count={0} action={make}><p>empty</p></ListColumn>)
  expect(screen.getByText('0')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'New thing' })).toBeInTheDocument()
  expect(screen.getByText('empty')).toBeInTheDocument()
})

it('a list that failed for a known reason says that reason instead', () => {
  render(<ListColumn title="Things" noun="Things" state={{ phase: 'failed', hasData: false }} count={0} failed={<p>Not shown: the vault is locked</p>}><p>empty</p></ListColumn>)
  expect(screen.getByText('Not shown: the vault is locked')).toBeInTheDocument()
  expect(screen.queryByText('List not loaded')).toBeNull()
})
