import { fireEvent, render, screen, within } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createParking, type Parking } from '../../core/sessions/parking'
import type { ParkingStatus, SessionInfo } from '../../core/wire/session'
import { PortsProvider } from '../bind/core'
import { ParkingMenu } from './ParkingMenu'

const s = (p: Partial<SessionInfo> = {}): SessionInfo => ({
  id: 's1', agent: null, model: 'm', runtime: 'r', channel: 'web', channelUserId: null, repoUrl: null,
  description: 'Fix the login redirect', autoSummary: null, firstMessageSnippet: null,
  createdAt: '2026-12-01T10:00:00Z', lastActive: '2026-12-01T10:00:00Z', tokensUsed: null, tokensTotal: null,
  lastEntryId: null, lastEntryAt: null, sessionStatus: 'active', ...p,
})

function show(status: ParkingStatus = 'active', make?: (put: Parking extends never ? never : (id: string, to: ParkingStatus) => Promise<never>) => Parking) {
  const fake = createFakePorts()
  let parking: Parking
  const calls: { id: string; to: ParkingStatus }[] = []
  if (make) parking = make(() => new Promise<never>(() => {}))
  else parking = createParking((id, to) => {
    calls.push({ id, to })
    return Promise.resolve({ ok: true, value: null })
  })
  render(
    <PortsProvider ports={fake.ports}>
      <ParkingMenu session={s()} status={status} parking={parking} />
    </PortsProvider>,
  )
  return { calls, parking }
}

const trigger = () => screen.getByRole('button', { name: /Change status for/ })

it('names the trigger with the session title and the current status', () => {
  show('backlog')
  // The title alone, or the status alone, would give every row the same name.
  expect(trigger()).toHaveAccessibleName('Change status for Fix the login redirect (currently Backlog)')
  expect(trigger()).toHaveAttribute('aria-haspopup', 'menu')
  expect(trigger()).toHaveAttribute('aria-expanded', 'false')
})

it('offers every status but the current one, and never the current one', () => {
  show('active')
  fireEvent.click(trigger())
  const items = within(screen.getByRole('menu')).getAllByRole('menuitem').map((b) => b.textContent)
  expect(items).toEqual(['Backlog', 'Done', 'Canceled'])
  expect(items).not.toContain('Active')
})

// Requirement 5's load-bearing half through the rendered menu: a PARKED row must
// offer Active. An implementation that never offers it passes every other test.
it('offers Active on a parked row', () => {
  show('done')
  fireEvent.click(trigger())
  const items = within(screen.getByRole('menu')).getAllByRole('menuitem').map((b) => b.textContent)
  expect(items).toEqual(['Active', 'Backlog', 'Canceled'])
})

it('opens on the keyboard, puts focus on the first item, and walks with the arrows', () => {
  show('active')
  trigger().focus()
  // A real key press, not a click: requirement 3 says the trigger is reachable
  // by KEYBOARD, and a click-based test would pass even if Enter did nothing.
  fireEvent.keyDown(trigger(), { key: 'Enter' })
  fireEvent.click(trigger())
  const items = within(screen.getByRole('menu')).getAllByRole('menuitem')
  expect(document.activeElement).toBe(items[0])
  fireEvent.keyDown(screen.getByRole('menu'), { key: 'ArrowDown' })
  expect(document.activeElement).toBe(items[1])
  fireEvent.keyDown(screen.getByRole('menu'), { key: 'ArrowUp' })
  expect(document.activeElement).toBe(items[0])
})

it('selecting an item moves the session and closes the menu', () => {
  const { calls } = show('active')
  fireEvent.click(trigger())
  fireEvent.click(screen.getByRole('menuitem', { name: 'Backlog' }))
  expect(calls).toEqual([{ id: 's1', to: 'backlog' }])
  expect(screen.queryByRole('menu')).toBeNull()
})

it('Escape closes without acting, and focus goes back to the trigger', () => {
  const { calls } = show('active')
  fireEvent.click(trigger())
  fireEvent.keyDown(document, { key: 'Escape' })
  expect(screen.queryByRole('menu')).toBeNull()
  expect(calls).toEqual([])
  expect(document.activeElement).toBe(trigger())
})

it('a press outside closes without acting', () => {
  const { calls } = show('active')
  fireEvent.click(trigger())
  fireEvent.mouseDown(document.body)
  expect(screen.queryByRole('menu')).toBeNull()
  expect(calls).toEqual([])
})

// The trigger must never be `display: none`: that would pass a "not visible"
// assertion while stranding every keyboard user.
it('is reachable by keyboard: it is a real button, not display:none', () => {
  show('active')
  expect(trigger().tagName).toBe('BUTTON')
  expect(trigger()).not.toHaveAttribute('tabindex', '-1')
})

it('items are not tab stops, and the trigger points at the menu', () => {
  show('active')
  fireEvent.click(trigger())
  for (const item of within(screen.getByRole('menu')).getAllByRole('menuitem')) {
    expect(item).toHaveAttribute('tabindex', '-1')
  }
  expect(trigger()).toHaveAttribute('aria-controls', screen.getByRole('menu').id)
})
