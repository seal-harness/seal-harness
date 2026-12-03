import { fireEvent, render, screen, within } from '@testing-library/react'
import { SubNav } from './SubNav'

it('each settings area is a link to its address; Ctrl click is left to the browser', () => {
  window.history.replaceState(null, '', '/settings/agents')
  render(<SubNav active="agents" />)
  const nav = screen.getByRole('navigation', { name: 'Settings' })
  expect(within(nav).getByRole('link', { name: 'Providers' })).toHaveAttribute('href', '/settings/providers')
  expect(within(nav).getByRole('link', { name: 'Agents' })).toHaveAttribute('aria-current', 'page')
  expect(fireEvent.click(within(nav).getByRole('link', { name: 'Providers' }), { ctrlKey: true })).toBe(true)
  expect(window.location.pathname).toBe('/settings/agents')
  expect(fireEvent.click(within(nav).getByRole('link', { name: 'Providers' }))).toBe(false)
  expect(window.location.pathname).toBe('/settings/providers')
})
