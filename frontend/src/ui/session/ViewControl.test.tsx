import { fireEvent, render, screen } from '@testing-library/react'
import { ViewControl } from './ViewControl'

const group = () => screen.getByRole('group', { name: 'How much of the session to show' })

it('names both views, so the reader can see what the choice is', () => {
  render(<ViewControl mode="readable" onChange={() => {}} />)
  expect(screen.getByRole('button', { name: 'Readable' })).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Everything' })).toBeInTheDocument()
})

it('shows which one is on, by pressed state and by the active chip', () => {
  const { rerender } = render(<ViewControl mode="readable" onChange={() => {}} />)
  expect(screen.getByRole('button', { name: 'Readable' })).toHaveAttribute('aria-pressed', 'true')
  expect(screen.getByRole('button', { name: 'Everything' })).toHaveAttribute('aria-pressed', 'false')
  expect(screen.getByRole('button', { name: 'Readable' })).toHaveClass('is-active')

  rerender(<ViewControl mode="everything" onChange={() => {}} />)
  expect(screen.getByRole('button', { name: 'Everything' })).toHaveAttribute('aria-pressed', 'true')
  expect(screen.getByRole('button', { name: 'Everything' })).toHaveClass('is-active')
  expect(screen.getByRole('button', { name: 'Readable' })).not.toHaveClass('is-active')
})

it('explains each view without relying on hovering: the group describes itself', () => {
  render(<ViewControl mode="readable" onChange={() => {}} />)
  const hint = document.getElementById(group().getAttribute('aria-describedby') ?? '')
  expect(hint?.textContent).toContain('Readable shows only your messages')
  expect(hint?.textContent).toContain('Everything shows every row')
})

it('reports the other view when the inactive one is clicked', () => {
  const seen: string[] = []
  render(<ViewControl mode="readable" onChange={(m) => seen.push(m)} />)
  fireEvent.click(screen.getByRole('button', { name: 'Everything' }))
  expect(seen).toEqual(['everything'])
})

it('reports nothing when the active one is clicked again', () => {
  const seen: string[] = []
  render(<ViewControl mode="readable" onChange={(m) => seen.push(m)} />)
  fireEvent.click(screen.getByRole('button', { name: 'Readable' }))
  expect(seen).toEqual([])
})
