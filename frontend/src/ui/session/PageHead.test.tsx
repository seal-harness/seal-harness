import { fireEvent, render, screen } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createParking } from '../../core/sessions/parking'
import type { SessionInfo } from '../../core/wire/session'
import type { SessionStatus } from '../../core/sessions/status'
import { PortsProvider } from '../bind/core'
import { PageHead } from './PageHead'

const s = (p: Partial<SessionInfo> = {}): SessionInfo => ({
  id: 's1', agent: 'reviewer', model: 'm', runtime: 'r', channel: 'web', channelUserId: null, repoUrl: null,
  description: 'Fix the login redirect', autoSummary: null, firstMessageSnippet: null,
  createdAt: '2026-12-01T10:00:00Z', lastActive: '2026-12-01T10:00:00Z', tokensUsed: null, tokensTotal: null,
  lastEntryId: null, lastEntryAt: null, machine: 'local', sessionStatus: 'done', ...p,
})

const idleStatus: SessionStatus = { state: { s: 'idle' }, waiting: 0, since: null }

function show(status: SessionStatus = idleStatus, session: SessionInfo = s()) {
  const fake = createFakePorts()
  // Record every write, so "accepts a change" is a claim a wrong implementation
  // fails: a menu whose onClick never called parking.set would record nothing.
  const calls: { id: string; to: string }[] = []
  const parking = createParking((id, to) => {
    calls.push({ id, to })
    return Promise.resolve({ ok: true, value: null })
  })
  render(
    <PortsProvider ports={fake.ports}>
      <PageHead
        sessionId={session.id}
        session={session}
        status={status}
        onStopped={() => undefined}
        files={{ open: false, panelId: 'p', buttonRef: { current: null }, toggle: () => undefined }}
        statusControl={{ parking, status: session.sessionStatus ?? 'active', session }}
      />
    </PortsProvider>,
  )
  return { fake, parking, calls }
}

// Requirement 6. Each absence is paired with a presence assertion in the SAME
// case: an absence assertion alone would pass against an empty render.
it('offers the status control and accepts a change; no Archive button and no Archived pill', () => {
  const { calls } = show()
  // Present, and selecting an item WRITES the status — the assertion a menu that
  // opened but did nothing would fail.
  const trigger = screen.getByRole('button', { name: /Change status for .*Fix the login redirect.*currently Done/ })
  expect(trigger).toBeInTheDocument()
  fireEvent.click(trigger)
  fireEvent.click(screen.getByRole('menuitem', { name: 'Active' }))
  expect(calls).toEqual([{ id: 's1', to: 'active' }])
  // Absent: the Archive button, the Archived pill, the archived notice.
  expect(screen.queryByRole('button', { name: /^Archive/ })).toBeNull()
  expect(screen.queryByText('Archived')).toBeNull()
  expect(screen.queryByText(/This session is archived/)).toBeNull()
})

it('shows the session title as a presence anchor beside the absences', () => {
  show()
  // Without this, the case above could pass on an empty render.
  expect(screen.getByText('Fix the login redirect')).toBeInTheDocument()
})

it('keeps "Stop this turn" available on its own for a working session, with no archiving', () => {
  show({ state: { s: 'working', turnId: 't' }, waiting: 0, since: null })
  expect(screen.getByRole('button', { name: 'Stop this turn' })).toBeInTheDocument()
  // The status menu stops nothing, and there is no "stop and archive" flow.
  expect(screen.queryByRole('button', { name: /archive/i })).toBeNull()
  expect(screen.queryByRole('dialog')).toBeNull()
})
