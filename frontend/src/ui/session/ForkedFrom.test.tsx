import { fireEvent, render, screen } from '@testing-library/react'
import { ForkedFrom } from './ForkedFrom'

it('links back to the session it was forked from, by its title', () => {
  render(<ForkedFrom id="s 0" title="Cache provider model list" />)
  const link = screen.getByRole('link', { name: 'Forked from Cache provider model list' })
  expect(link).toHaveAttribute('href', '/sessions/s%200')
  fireEvent.click(link)
  expect(window.location.pathname).toBe('/sessions/s%200')
})

it('names the original plainly when its title is not known', () => {
  render(<ForkedFrom id="s0" title={null} />)
  expect(screen.getByRole('link', { name: 'Forked from the original session' })).toHaveAttribute('href', '/sessions/s0')
})
