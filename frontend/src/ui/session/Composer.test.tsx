import { fireEvent, render, screen } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createDrafts } from '../../core/drafts/drafts'
import { createTray } from '../../core/attachments/tray'
import { PortsProvider } from '../bind/core'
import { Composer } from './Composer'

/**
 * Requirement 7: no session page is read-only, and there is no Restore control
 * anywhere. The read-only prop is deleted outright rather than defaulted off, so
 * a message box has no way to be disabled by a session's status — which is why
 * this test is about the ABSENCE of that branch as much as about typing.
 */
it('accepts a message for any session, with no read-only state and no Restore copy', () => {
  const fake = createFakePorts()
  const drafts = createDrafts(fake.ports.tabStore)
  const tray = createTray({ upload: () => new Promise(() => {}), newId: () => 'u' })
  render(
    <PortsProvider ports={fake.ports}>
      <Composer sessionId="s1" drafts={drafts} tray={tray} label="Fix the login redirect" />
    </PortsProvider>,
  )
  const box = screen.getByRole('textbox')
  // Presence anchor: the box renders and is enabled, so the absence assertions
  // below are not passing against an empty or disabled render.
  expect(box).toBeInTheDocument()
  expect(box).toBeEnabled()
  fireEvent.change(box, { target: { value: 'hello' } })
  expect(box).toHaveValue('hello')
  // No Restore copy and no read-only notice anywhere in the message area.
  expect(screen.queryByText(/Restore/)).toBeNull()
  expect(screen.queryByText(/read-only/i)).toBeNull()
})
