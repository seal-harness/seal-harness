import { render } from '@testing-library/react'
import type { SessionStatus } from '../../core/sessions/status'
import { StatusBar } from './StatusBar'

const idle: SessionStatus = { state: { s: 'idle' }, waiting: 0, since: null }

it('leaves out every figure the gateway did not send', () => {
  const { container, rerender } = render(<StatusBar status={idle} />)
  expect(container).toBeEmptyDOMElement()
  rerender(<StatusBar status={{ state: { s: 'working', turnId: 't1' }, waiting: 0, since: null }} />)
  expect(container).toBeEmptyDOMElement()
})

it('says since when the turn runs, while it runs', () => {
  const since = new Date(2026, 10, 30, 14, 2).toISOString()
  const { container } = render(<StatusBar status={{ state: { s: 'working', turnId: 't1' }, waiting: 0, since }} />)
  expect(container).toHaveTextContent(/^Working since 14:02$/)
})

it('while live updates are down, says since when instead of a running time', () => {
  const since = new Date(2026, 10, 30, 14, 2).toISOString()
  const lost = new Date(2026, 10, 30, 14, 21).toISOString()
  const { container } = render(<StatusBar status={{ state: { s: 'working', turnId: 't1' }, waiting: 0, since }} offlineSince={lost} />)
  expect(container).toHaveTextContent(/^Disconnected since 14:21$/)
})
