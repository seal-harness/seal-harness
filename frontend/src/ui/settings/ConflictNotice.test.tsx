import { fireEvent, render, screen } from '@testing-library/react'
import { ConflictNotice } from './ConflictNotice'

const rows = [{ label: 'Instructions', mine: 'Mine', saved: 'Theirs' }, { label: 'Description', mine: 'same', saved: 'same' }]

it('loading the saved version asks first, and only a confirm drops the typed text', () => {
  const load = vi.fn()
  render(<ConflictNotice what="skill" rows={rows} onKeepMine={() => {}} onLoadSaved={load} />)
  fireEvent.click(screen.getByRole('button', { name: 'Load the saved one' }))
  const dialog = screen.getByRole('dialog', { name: 'Load the saved skill?' })
  expect(load).not.toHaveBeenCalled()
  fireEvent.click(screen.getByRole('button', { name: 'Cancel' }))
  expect(load).not.toHaveBeenCalled()
  expect(dialog).not.toBeInTheDocument()

  fireEvent.click(screen.getByRole('button', { name: 'Load the saved one' }))
  fireEvent.click(screen.getByRole('dialog').querySelector('.btn-danger')!)
  expect(load).toHaveBeenCalledTimes(1)
})

it('compare shows the differing fields, yours beside the saved one', () => {
  render(<ConflictNotice what="skill" rows={rows} onKeepMine={() => {}} onLoadSaved={() => {}} />)
  expect(screen.queryByRole('group')).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Compare' }))
  const both = screen.getByRole('group', { name: 'Your edits and the saved version' })
  expect(both).toHaveTextContent('InstructionsYoursMineSavedTheirs')
  expect(both).not.toHaveTextContent('Description')
})
