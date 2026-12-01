import { render, screen } from '@testing-library/react'
import { ActionFailed } from '../automation/ActionFailed'
import { SaveFailed } from './results'

const at = new Date(2026, 11, 1, 9, 30).getTime()

it('an unreadable settings file says to fix the file, not to save again', () => {
  const message = "Seal can't read its settings file, so nothing was shown or changed. Fix the file, then try again."
  render(<SaveFailed state={{ phase: 'failed', error: { kind: 'failed', status: 503, message, code: 'settings_unreadable' } }} at={at} />)
  const card = screen.getByRole('alert')
  expect(card).toHaveTextContent('Fix the settings file on the machine Seal runs on, then save again.')
  expect(card).not.toHaveTextContent('A short interruption')
})

it('a locked vault says to reopen it before saving again', () => {
  render(<SaveFailed state={{ phase: 'failed', error: { kind: 'failed', status: 500, message: 'vault locked — run /vault unlock', code: 'vault_locked' } }} at={at} />)
  expect(screen.getByRole('alert')).toHaveTextContent('Reopen the vault, then save again.')
})

it('any other failure still suggests saving again', () => {
  render(<SaveFailed state={{ phase: 'failed', error: { kind: 'failed', status: 500, message: 'Boom.' } }} at={at} />)
  expect(screen.getByRole('alert')).toHaveTextContent('Save again. A short interruption on the server is the usual cause.')
})

it('an action other than Save says the same for an unreadable settings file', () => {
  render(<ActionFailed state={{ phase: 'failed', error: { kind: 'failed', status: 503, message: 'x', code: 'settings_unreadable' } }} at={at} title="The channel was not removed" />)
  expect(screen.getByRole('alert')).toHaveTextContent('Fix the settings file on the machine Seal runs on, then try again.')
})

it('a form without Revert does not point at one', () => {
  const { unmount } = render(<SaveFailed state={{ phase: 'refused', error: { kind: 'refused', message: 'machine already exists' } }} at={at} />)
  expect(screen.getByRole('alert')).toHaveTextContent('Or press Revert')
  unmount()
  render(<SaveFailed state={{ phase: 'refused', error: { kind: 'refused', message: 'machine already exists' } }} at={at} revert={false} />)
  expect(screen.getByRole('alert')).not.toHaveTextContent('Revert')
})
