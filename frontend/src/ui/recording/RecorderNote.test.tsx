import { act, render, screen } from '@testing-library/react'
import type { CaptureFacts } from '../../core/bugreport/facts'
import { createActionRecord } from '../../core/bugreport/action'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createScreenshot } from '../../core/capture/screenshot'
import { fakeScreenshotDevice } from '../../core/capture/testing'
import { createRecorder } from '../../core/recording/recorder'
import { fakeRecordingDevice } from '../../core/recording/testing'
import { RecorderNote } from './RecordingPreview'

const tick = () => new Promise((r) => setTimeout(r, 0))

const FACTS: CaptureFacts = {
  page: '/sessions/a',
  at: 0,
  browser: 'TestAgent/1.0',
  window: { width: 800, height: 600, dpr: 1, screenWidth: 800, screenHeight: 600 },
}

function setup(recSupport: 'ok' | 'insecure' | 'unsupported' = 'ok', shotSupport: 'ok' | 'insecure' | 'unsupported' = 'ok') {
  const fake = createFakePorts()
  const recDevice = fakeRecordingDevice({ support: recSupport })
  const shotDevice = fakeScreenshotDevice({ support: shotSupport })
  const recorder = createRecorder(recDevice, { clock: fake.ports.clock, save: () => {} })
  const screenshot = createScreenshot(shotDevice, { save: () => {} })
  const action = createActionRecord()
  const view = render(<RecorderNote recorder={recorder} screenshot={screenshot} action={action} address="http://192.168.1.20:8080" />)
  return { recDevice, shotDevice, recorder, screenshot, action, view }
}

it('shows a standing warning when it cannot record here, naming the action', async () => {
  const { recorder } = setup('insecure')
  await act(async () => { await recorder.start(FACTS); await tick() })
  const warn = screen.getByRole('status')
  expect(warn).toHaveTextContent('Recording needs https:// or localhost. This page is at http://192.168.1.20:8080.')
  expect(warn.className).toContain('is-warn')
})

it('names the screenshot in its own sentence when a screenshot cannot be taken here', async () => {
  const { screenshot, action } = setup('ok', 'insecure')
  await act(async () => { action.set('screenshot'); await screenshot.start(FACTS); await tick() })
  expect(screen.getByRole('status')).toHaveTextContent('Screenshot needs https:// or localhost. This page is at http://192.168.1.20:8080.')
})

it('gives one quiet line for a cancelled capture, with no banner treatment', async () => {
  const { recorder, recDevice } = setup()
  recDevice.refuse('dismissed')
  await act(async () => { await recorder.start(FACTS); await tick() })
  const plain = screen.getByRole('status')
  expect(plain).toHaveTextContent('Nothing was recorded.')
  expect(plain.className).not.toContain('is-warn')
  expect(plain.className).toContain('t-meta')
})

it('says nothing at all while it records', async () => {
  const { recorder } = setup()
  await act(async () => { await recorder.start(FACTS); await tick() })
  expect(screen.queryByRole('status')).toBeNull()
})

it('answers the press that just happened: a screenshot press replaces the recording sentence', async () => {
  const { recorder, screenshot, action } = setup('insecure', 'insecure')
  await act(async () => { await recorder.start(FACTS); await tick() })
  expect(screen.getByRole('status')).toHaveTextContent('Recording needs')
  await act(async () => { action.set('screenshot'); await screenshot.start(FACTS); await tick() })
  expect(screen.getByRole('status')).toHaveTextContent('Screenshot needs')
})
