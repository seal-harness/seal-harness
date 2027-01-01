import { act, fireEvent, render, screen } from '@testing-library/react'
import { BugMenu } from './BugMenu'

const pointer = (type: 'mouse' | 'touch') => ({ pointerType: type })

it('is a button a screen reader calls "Report a bug"', () => {
  render(<BugMenu onPick={() => {}} />)
  const b = screen.getByRole('button', { name: 'Report a bug' })
  expect(b).toBeInTheDocument()
  expect(b).toHaveAttribute('aria-haspopup', 'true')
  expect(b).toHaveAttribute('aria-expanded', 'false')
})

it('hovering with a mouse opens the two items; a touch pointerenter alone does not', () => {
  render(<BugMenu onPick={() => {}} />)
  const box = document.querySelector('.bug-menu')!
  fireEvent.pointerEnter(box, pointer('touch'))
  expect(screen.queryByRole('group', { name: 'Report a bug' })).toBeNull()
  fireEvent.pointerEnter(box, pointer('mouse'))
  const panel = screen.getByRole('group', { name: 'Report a bug' })
  expect(panel).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Record a video' })).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Screenshot a region' })).toBeInTheDocument()
})

it('a tap opens the panel, and choosing an item picks it and closes', () => {
  const picked: string[] = []
  render(<BugMenu onPick={(c) => picked.push(c)} />)
  fireEvent.click(screen.getByRole('button', { name: 'Report a bug' }))
  expect(screen.getByRole('group', { name: 'Report a bug' })).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Screenshot a region' }))
  expect(picked).toEqual(['screenshot'])
  expect(screen.queryByRole('group', { name: 'Report a bug' })).toBeNull()
})

it('Escape closes the panel and returns focus to the icon', () => {
  render(<BugMenu onPick={() => {}} />)
  const icon = screen.getByRole('button', { name: 'Report a bug' })
  fireEvent.focus(icon)
  expect(screen.getByRole('group', { name: 'Report a bug' })).toBeInTheDocument()
  fireEvent.keyDown(icon, { key: 'Escape' })
  expect(screen.queryByRole('group', { name: 'Report a bug' })).toBeNull()
  expect(document.activeElement).toBe(icon)
})

it('an outside pointerdown closes the panel', () => {
  render(<div><button type="button">elsewhere</button><BugMenu onPick={() => {}} /></div>)
  fireEvent.click(screen.getByRole('button', { name: 'Report a bug' }))
  expect(screen.getByRole('group', { name: 'Report a bug' })).toBeInTheDocument()
  fireEvent.pointerDown(screen.getByRole('button', { name: 'elsewhere' }))
  expect(screen.queryByRole('group', { name: 'Report a bug' })).toBeNull()
})

it('choosing an item returns focus to the icon before the picker opens', async () => {
  let sawFocus: Element | null = null
  render(<BugMenu onPick={() => { sawFocus = document.activeElement }} />)
  const icon = screen.getByRole('button', { name: 'Report a bug' })
  await act(async () => { fireEvent.click(icon) })
  fireEvent.click(screen.getByRole('button', { name: 'Record a video' }))
  expect(sawFocus).toBe(icon)
})
