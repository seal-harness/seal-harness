import { fireEvent, render, screen } from '@testing-library/react'
import { Outcome } from './NewSessionPage'

it('"Open the session" is a link to it: a plain click hands over in the app, Ctrl click is left to the browser', () => {
  const opened: string[] = []
  render(<Outcome state={{ phase: 'send-unsure', sessionId: 's9' }} onAnyway={() => {}} onSendAgain={() => {}} onOpen={(id) => opened.push(id)} />)
  const open = screen.getByRole('link', { name: 'Open the session' })
  expect(open).toHaveAttribute('href', '/sessions/s9')
  expect(fireEvent.click(open, { ctrlKey: true })).toBe(true)
  expect(opened).toEqual([])
  expect(fireEvent.click(open)).toBe(false)
  expect(opened).toEqual(['s9'])
})
