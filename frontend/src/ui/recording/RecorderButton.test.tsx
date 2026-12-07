import { act, fireEvent, render, screen } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createRecorder } from '../../core/recording/recorder'
import { fakeRecordingDevice } from '../../core/recording/testing'
import { InjectedRecorderProvider } from './context'
import { RecorderButton } from './RecorderButton'

const tick = () => new Promise((r) => setTimeout(r, 0))

function setup(opts: { support?: 'ok' | 'insecure' | 'unsupported' } = {}) {
  const fake = createFakePorts()
  const device = fakeRecordingDevice(opts)
  const saved: string[] = []
  const rec = createRecorder(device, { clock: fake.ports.clock, save: (name) => saved.push(name) })
  render(<InjectedRecorderProvider recorder={rec}><RecorderButton /></InjectedRecorderProvider>)
  return { fake, device, rec, saved }
}

const press = async (name: string) => {
  await act(async () => { fireEvent.click(screen.getByRole('button', { name })); await tick() })
}

it('offers a button a screen reader calls "Record a video"', () => {
  setup()
  expect(screen.getByRole('button', { name: 'Record a video' })).toBeInTheDocument()
})

it('asks the browser for a window, and says so while it waits', async () => {
  const { device } = setup()
  device.hold()
  await press('Record a video')
  expect(device.starts()).toBe(1)
  expect(screen.getByRole('button', { name: 'Record a video' })).toBeDisabled()
})

it('replaces itself with a Stop control, a live figure and the word Recording', async () => {
  const { device, fake } = setup()
  await press('Record a video')
  expect(device.starts()).toBe(1)
  expect(screen.queryByRole('button', { name: 'Record a video' })).toBeNull()
  expect(screen.getByRole('button', { name: 'Stop recording' })).toBeInTheDocument()
  expect(screen.getByText('Recording.')).toBeInTheDocument()

  await act(async () => { fake.advance(3000); await tick() })
  expect(screen.getByText('00:03')).toBeInTheDocument()
})

it('keeps the record button out of the DOM while recording, so its name never changes', async () => {
  const { device } = setup()
  await press('Record a video')
  const names = screen.queryAllByRole('button').map((b) => b.getAttribute('aria-label') ?? b.textContent)
  expect(names).toContain('Stop recording')
  expect(names).not.toContain('Record a video')
  expect(device.starts()).toBe(1)
})

it('stops when Stop is pressed', async () => {
  const { device, rec } = setup()
  await press('Record a video')
  await press('Stop recording')
  expect(rec.get().s).toBe('ready')
  expect(device.stops()).toBe(1)
})

it('moves focus to Stop when it takes the record button\'s place', async () => {
  setup()
  await press('Record a video')
  expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Stop recording' }))
})
