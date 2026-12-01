import { act, fireEvent, render, screen, within } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createPerf, PERF_KEY } from '../../core/perf/perf'
import { PortsProvider } from '../bind/core'
import { PerfPanel } from './PerfPanel'

function show() {
  const fake = createFakePorts()
  const recorder = createPerf({ now: () => 0 })
  render(<PortsProvider ports={fake.ports}><PerfPanel recorder={recorder} /></PortsProvider>)
  return { fake, recorder }
}

const press = (init: KeyboardEventInit) => act(() => { fireEvent.keyDown(window, init) })

it('Ctrl Shift P shows the panel and keeps the choice; it shows samples by group, drawn once per frame', () => {
  const { fake, recorder } = show()
  expect(screen.queryByRole('complementary', { name: 'Performance' })).toBeNull()
  press({ key: 'P', ctrlKey: true, shiftKey: true })
  expect(fake.ports.sharedStore.get(PERF_KEY)).toBe('1')
  act(() => fake.flushFrames())
  const panel = screen.getByRole('complementary', { name: 'Performance' })
  expect(panel).toHaveTextContent('No samples yet.')

  act(() => {
    recorder.record('transcript.load', 12, 50)
    recorder.record('server.GET /api/lists', 3, undefined, { status: 200 })
  })
  expect(panel).not.toHaveTextContent('transcript.load')
  act(() => fake.flushFrames())
  expect(within(screen.getByRole('region', { name: 'Transcript' })).getByText('transcript.load')).toBeInTheDocument()
  expect(panel).toHaveTextContent('12 ms · med 12 · max 12 · 1× · n=50')
  expect(within(screen.getByRole('region', { name: 'Server' })).getByText('server.GET /api/lists')).toBeInTheDocument()

  fireEvent.click(screen.getByRole('button', { name: 'Clear' }))
  act(() => fake.flushFrames())
  expect(panel).toHaveTextContent('No samples yet.')

  press({ key: 'p', metaKey: true, shiftKey: true })
  act(() => fake.flushFrames())
  expect(screen.queryByRole('complementary', { name: 'Performance' })).toBeNull()
  expect(fake.ports.sharedStore.get(PERF_KEY)).toBeNull()
  expect(recorder.enabled()).toBe(false)
})

it('Alt arrows and plain P are left to the page', () => {
  const { recorder } = show()
  press({ key: 'ArrowDown', altKey: true })
  press({ key: 'P', shiftKey: true })
  press({ key: 'P', ctrlKey: true, shiftKey: true, altKey: true })
  expect(recorder.enabled()).toBe(false)
})

it('follows another tab turning it on, and Hide turns it off', () => {
  const { fake, recorder } = show()
  act(() => fake.changeElsewhere(PERF_KEY, '1'))
  act(() => fake.flushFrames())
  expect(recorder.enabled()).toBe(true)
  fireEvent.click(screen.getByRole('button', { name: 'Hide the performance panel' }))
  act(() => fake.flushFrames())
  expect(screen.queryByRole('complementary', { name: 'Performance' })).toBeNull()
  expect(fake.ports.sharedStore.get(PERF_KEY)).toBeNull()
})
