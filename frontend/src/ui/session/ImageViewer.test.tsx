import { fireEvent, render, screen } from '@testing-library/react'
import type { MessageRow as Row, RowAttachment } from '../../core/transcript/messages'
import { MessageRow } from './MessageRow'

const image = (name: string): RowAttachment => ({
  key: name, kind: 'image', name, mediaType: 'image/png', size: 10, view: `/v/${name}`, download: `/d/${name}`,
})
const row: Row = {
  kind: 'message', key: '1', entry: '1', from: 'you', sender: null, at: new Date(2026, 11, 1).toISOString(), model: null, tokens: null,
  text: 'Look', streaming: false, attachments: [image('a.png'), image('b.png'), image('c.png')],
}

it('an image opens large in a dialog; arrows step through the message’s images; Escape closes and focus goes to the image last shown', () => {
  render(<MessageRow row={row} agent="seal" />)
  const thumb = screen.getByRole('link', { name: 'View b.png' })
  thumb.focus()
  fireEvent.click(thumb)
  const dialog = screen.getByRole('dialog', { name: 'b.png' })
  expect(dialog).toHaveTextContent('2 of 3')
  expect(dialog).toContainElement(document.activeElement as HTMLElement)
  expect(screen.getByRole('link', { name: 'Open b.png in a new tab' })).toHaveAttribute('href', '/v/b.png')
  expect(screen.getByRole('link', { name: 'Download b.png' })).toHaveAttribute('href', '/d/b.png')

  fireEvent.keyDown(dialog, { key: 'ArrowRight' })
  expect(screen.getByRole('dialog', { name: 'c.png' })).toHaveTextContent('3 of 3')
  fireEvent.click(screen.getByRole('button', { name: 'Next image' }))
  expect(screen.getByRole('dialog', { name: 'a.png' })).toHaveTextContent('1 of 3')
  fireEvent.keyDown(screen.getByRole('dialog'), { key: 'ArrowLeft' })
  expect(screen.getByRole('dialog', { name: 'c.png' })).toBeInTheDocument()

  fireEvent.keyDown(screen.getByRole('dialog'), { key: 'Escape' })
  expect(screen.queryByRole('dialog')).toBeNull()
  expect(document.activeElement).toBe(screen.getByRole('link', { name: 'View c.png' }))
})

it('Close and a click beside the image close it too', () => {
  render(<MessageRow row={row} agent="seal" />)
  fireEvent.click(screen.getByRole('link', { name: 'View a.png' }))
  fireEvent.click(screen.getByRole('button', { name: 'Close' }))
  expect(screen.queryByRole('dialog')).toBeNull()
  fireEvent.click(screen.getByRole('link', { name: 'View a.png' }))
  fireEvent.click(document.querySelector('.lightbox-backdrop')!)
  expect(screen.queryByRole('dialog')).toBeNull()
})

it('a single image has no stepping', () => {
  render(<MessageRow row={{ ...row, attachments: [image('a.png')] }} agent="seal" />)
  fireEvent.click(screen.getByRole('link', { name: 'View a.png' }))
  expect(screen.getByRole('dialog', { name: 'a.png' })).not.toHaveTextContent('1 of 1')
  expect(screen.queryByRole('button', { name: 'Next image' })).toBeNull()
})
