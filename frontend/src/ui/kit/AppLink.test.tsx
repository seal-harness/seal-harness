import { fireEvent, render, screen } from '@testing-library/react'
import { AppLink } from './AppLink'

beforeEach(() => window.history.replaceState(null, '', '/'))

it('is a real link to the route\'s address', () => {
  render(<AppLink to={{ page: 'settings', section: 'agents' }}>Agents</AppLink>)
  expect(screen.getByRole('link', { name: 'Agents' })).toHaveAttribute('href', '/settings/agents')
})

it('handles a plain click in the app: no page load, the address changes', () => {
  render(<AppLink to={{ page: 'session', id: 's 1' }}>Open</AppLink>)
  const handled = !fireEvent.click(screen.getByRole('link', { name: 'Open' }))
  expect(handled).toBe(true)
  expect(window.location.pathname).toBe('/sessions/s%201')
})

it.each([
  ['Ctrl', { ctrlKey: true }],
  ['Cmd', { metaKey: true }],
  ['Shift', { shiftKey: true }],
  ['Alt', { altKey: true }],
  ['middle button', { button: 1 }],
])('leaves a %s click to the browser (a new tab or window)', (_, init) => {
  render(<AppLink to={{ page: 'health' }}>Health</AppLink>)
  const left = fireEvent.click(screen.getByRole('link', { name: 'Health' }), init)
  expect(left).toBe(true)
  expect(window.location.pathname).toBe('/')
})

it('runs its own plain-click step in place of the plain navigation', () => {
  const onNavigate = vi.fn()
  render(<AppLink to={{ page: 'start' }} onNavigate={onNavigate}>New</AppLink>)
  window.history.replaceState(null, '', '/health')
  expect(fireEvent.click(screen.getByRole('link', { name: 'New' }))).toBe(false)
  expect(onNavigate).toHaveBeenCalledTimes(1)
  expect(window.location.pathname).toBe('/health')
  fireEvent.click(screen.getByRole('link', { name: 'New' }), { ctrlKey: true })
  expect(onNavigate).toHaveBeenCalledTimes(1)
})

it('does nothing more when its own click handler already took the click', () => {
  render(<AppLink to={{ page: 'machines' }} onClick={(e) => e.preventDefault()}>Machines</AppLink>)
  fireEvent.click(screen.getByRole('link', { name: 'Machines' }))
  expect(window.location.pathname).toBe('/')
})
