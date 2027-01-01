import { act, fireEvent, render, screen } from '@testing-library/react'
import type { CaptureFacts } from '../../core/bugreport/facts'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createRecorder } from '../../core/recording/recorder'
import { fakeRecordingDevice } from '../../core/recording/testing'
import { RecorderNote, RecordingPreview } from './RecordingPreview'

const tick = () => new Promise((r) => setTimeout(r, 0))

const FACTS: CaptureFacts = {
  page: '/sessions/a',
  at: new Date(2026, 11, 7, 14, 2, 33).getTime(),
  browser: 'TestAgent/1.0',
  window: { width: 800, height: 600, dpr: 1, screenWidth: 800, screenHeight: 600 },
}

function setup() {
  const fake = createFakePorts()
  const device = fakeRecordingDevice()
  const saved: { name: string; bytes: Blob }[] = []
  const rec = createRecorder(device, { clock: fake.ports.clock, save: (name, bytes) => saved.push({ name, bytes }) })
  let closed = 0
  const view = () => <RecordingPreview recorder={rec} onClose={() => { closed++ }} />
  render(view())
  return { fake, device, rec, saved, remount: () => view(), closed: () => closed }
}

/** Record, then stop, so the preview is open on real (fake-device) bytes. */
async function recordThenStop(rec: ReturnType<typeof createRecorder>, device: ReturnType<typeof fakeRecordingDevice>) {
  await act(async () => { await rec.start(FACTS); await tick() })
  await act(async () => { await rec.stop(); await tick() })
  return device
}

it('opens on the recording, named, with its length and size', async () => {
  const { rec, device } = setup()
  await recordThenStop(rec, device)
  // The component re-renders from the store, so the dialog appears by itself.
  expect(screen.getByRole('heading', { name: 'Recorded video' })).toBeInTheDocument()
  expect(screen.getByLabelText('The recording')).toBeInTheDocument()
  expect(screen.getByText(/seconds ·/)).toBeInTheDocument()
})

it('puts focus on Save, the only outcome that keeps the take', async () => {
  const { rec, device } = setup()
  await recordThenStop(rec, device)
  await act(tick)
  expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Save' }))
})

it('saves under the name it says, and keeps the preview open', async () => {
  const v = setup()
  await recordThenStop(v.rec, v.device)
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Save' })); await tick() })
  expect(v.saved).toHaveLength(1)
  expect(v.saved[0]!.name).toMatch(/^seal-recording-.*\.webm$/)
  expect(v.closed()).toBe(0)
  expect(v.rec.get().s).toBe('ready')
})

it('writes nothing when Discard is pressed, and closes', async () => {
  const v = setup()
  await recordThenStop(v.rec, v.device)
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Discard' })); await tick() })
  expect(v.saved).toEqual([])
  expect(v.closed()).toBe(1)
  expect(v.rec.get().s).toBe('idle')
})

it('writes nothing when Escape is pressed, and closes', async () => {
  const v = setup()
  await recordThenStop(v.rec, v.device)
  await act(async () => { fireEvent.keyDown(screen.getByRole('dialog'), { key: 'Escape' }); await tick() })
  expect(v.saved).toEqual([])
  expect(v.closed()).toBe(1)
  expect(v.rec.get().s).toBe('idle')
})

it('says nothing was captured, and offers no Save, when the capture was empty', async () => {
  const { rec, device } = setup()
  device.yields(null)
  await recordThenStop(rec, device)
  expect(screen.getByText('Nothing was captured.')).toBeInTheDocument()
  expect(screen.queryByRole('button', { name: 'Save' })).toBeNull()
  // With no Save, focus goes to the only action there is.
  await act(tick)
  expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Discard' }))
})

it('revokes the object URL it made when it closes', async () => {
  const urls: string[] = []
  const create = vi.spyOn(URL, 'createObjectURL').mockImplementation(() => { const u = `blob:test/${urls.length}`; urls.push(u); return u })
  const revoke = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {})
  try {
    const v = setup()
    await recordThenStop(v.rec, v.device)
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Discard' })); await tick() })
    expect(create).toHaveBeenCalledTimes(1)
    expect(revoke).toHaveBeenCalledWith(urls[0])
  } finally {
    create.mockRestore()
    revoke.mockRestore()
  }
})

it('shows a standing warning when it cannot record here, and a quiet line for a cancel', async () => {
  const fake = createFakePorts()
  const insecure = fakeRecordingDevice({ support: 'insecure' })
  const a = createRecorder(insecure, { clock: fake.ports.clock, save: () => {} })
  const view = render(<RecorderNote recorder={a} address="http://192.168.1.20:8080" />)
  await act(async () => { await a.start(FACTS); await tick() })
  const warn = screen.getByRole('status')
  expect(warn).toHaveTextContent('Recording needs https:// or localhost. This page is at http://192.168.1.20:8080.')
  expect(warn.className).toContain('is-warn')

  const ok = fakeRecordingDevice()
  const b = createRecorder(ok, { clock: fake.ports.clock, save: () => {} })
  ok.refuse('dismissed')
  view.rerender(<RecorderNote recorder={b} address="https://x" />)
  await act(async () => { await b.start(FACTS); await tick() })
  const plain = screen.getByRole('status')
  expect(plain).toHaveTextContent('Nothing was recorded.')
  // Amendment 1: no banner. No warning treatment, no background class.
  expect(plain.className).not.toContain('is-warn')
  expect(plain.className).toContain('t-meta')
})

it('says nothing at all while it records', async () => {
  const fake = createFakePorts()
  const device = fakeRecordingDevice()
  const rec = createRecorder(device, { clock: fake.ports.clock, save: () => {} })
  render(<RecorderNote recorder={rec} address="https://x" />)
  await recordThenStop(rec, device)
  expect(screen.queryByRole('status')).toBeNull()
})
