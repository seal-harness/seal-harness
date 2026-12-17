import { act, render } from '@testing-library/react'
import type { Ports } from '../../core/ports'
import type { SessionStatus } from '../../core/sessions/status'
import { PortsProvider } from '../bind/core'
import { StatusBar, WorkingLine } from './StatusBar'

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

it("says the session's token total, from tokensTotal only, beside the other figures", () => {
  const since = new Date(2026, 10, 30, 14, 2).toISOString()
  const { container, rerender } = render(<StatusBar status={idle} tokensTotal={42_317} />)
  expect(container).toHaveTextContent(/^42\.3k tokens used in total$/)
  rerender(<StatusBar status={{ state: { s: 'working', turnId: 't1' }, waiting: 0, since }} tokensTotal={900} />)
  expect(container).toHaveTextContent(/^900 tokens used in totalWorking since 14:02$/)
  rerender(<StatusBar status={idle} tokensTotal={null} />)
  expect(container).toBeEmptyDOMElement()
})

it('says how full the context window is, like 30 / 8.2k (0%)', () => {
  const { container, rerender } = render(<StatusBar status={idle} context={{ used: 30, window: 8192 }} />)
  expect(container).toHaveTextContent(/^Context 30 \/ 8\.2k \(0%\)$/)
  rerender(<StatusBar status={idle} context={{ used: 4096, window: null }} />)
  expect(container).toHaveTextContent(/^Context 4\.1k used$/)
})

it('shows the tool-call figures: a green check and a red cross with their percentages', () => {
  const { container } = render(<StatusBar status={idle} toolCalls={{ ok: 33, failed: 1 }} />)
  const bar = container.querySelector('.statusbar')!
  expect(bar).toHaveTextContent('97% succeeded')
  expect(bar).toHaveTextContent('3% failed')
  const ok = Array.from(bar.querySelectorAll('.ok')).find((n) => n.textContent?.includes('succeeded'))
  const bad = Array.from(bar.querySelectorAll('.bad')).find((n) => n.textContent?.includes('failed'))
  expect(ok).toBeTruthy()
  expect(bad).toBeTruthy()
  expect(ok?.getAttribute('title')).toBe('97% of tool calls succeeded (33 of 34)')
  expect(bad?.getAttribute('title')).toBe('3% of tool calls failed (1 of 34)')
})

it('shows the figures in the disconnected bar too', () => {
  const lost = new Date(2026, 10, 30, 14, 21).toISOString()
  const { container } = render(<StatusBar status={idle} offlineSince={lost} toolCalls={{ ok: 1, failed: 1 }} />)
  expect(container).toHaveTextContent('50% succeeded')
  expect(container).toHaveTextContent('50% failed')
})

it('shows neither figure when there is no tally, or nothing was counted', () => {
  const { container, rerender } = render(<StatusBar status={idle} toolCalls={null} />)
  expect(container).toBeEmptyDOMElement()
  rerender(<StatusBar status={idle} toolCalls={{ ok: 0, failed: 0 }} />)
  expect(container).toBeEmptyDOMElement()
  rerender(<StatusBar status={idle} toolCalls={{ ok: 0, failed: 0 }} tokensTotal={900} />)
  expect(container).toHaveTextContent(/^900 tokens used in total$/)
  expect(container).not.toHaveTextContent('succeeded')
})

it('renders the bar when the tally is the only figure a session has', () => {
  // A fresh connected session with tool calls and no context, tokens or age.
  const { container } = render(<StatusBar status={idle} toolCalls={{ ok: 2, failed: 0 }} />)
  expect(container.querySelector('.statusbar')).toBeTruthy()
  expect(container).toHaveTextContent('100% succeeded')
  expect(container).toHaveTextContent('0% failed')
})

it('names the tool the agent runs now', () => {
  const working: SessionStatus = { state: { s: 'working', turnId: 't1' }, waiting: 0, since: null }
  const { container, rerender } = render(<WorkingLine agent="seal-coder" status={working} />)
  expect(container).toHaveTextContent('seal-coder is working. You can stop this turn at any time.')
  rerender(<WorkingLine agent="seal-coder" status={working} tool="SHELL_EXEC: make lint" />)
  expect(container).toHaveTextContent('seal-coder is running SHELL_EXEC: make lint')
})

it('counts how long the session has existed', () => {
  let now = Date.parse('2026-11-30T14:03:05Z')
  let tick: (() => void) | null = null
  const ports = { clock: { now: () => now, setTimer: (_ms: number, fn: () => void) => ((tick = fn), () => { tick = null }) } } as unknown as Ports
  const { container } = render(<PortsProvider ports={ports}><StatusBar status={idle} createdAt="2026-11-30T14:02:00Z" /></PortsProvider>)
  expect(container).toHaveTextContent(/^Session 01:05$/)
  now += 1000
  act(() => tick?.())
  expect(container).toHaveTextContent(/^Session 01:06$/)
})
