import { artifactText, windowText, type Artifact, type CaptureFacts } from './facts'

const facts: CaptureFacts = {
  page: '/sessions/20261207-140233-123',
  at: Date.UTC(2026, 11, 7, 14, 2, 33),
  browser: 'Mozilla/5.0 (X11; Linux x86_64)',
  window: { width: 1440, height: 900, dpr: 2, screenWidth: 1728, screenHeight: 1117 },
}

const png: Artifact = { kind: 'image', bytes: new Blob(['x'], { type: 'image/png' }), type: 'image/png', width: 1240, height: 480 }
const video: Artifact = { kind: 'video', bytes: new Blob(['x'], { type: 'video/webm' }), type: 'video/webm', ms: 6000 }

it('states the window, the pixel ratio and the screen as one row', () => {
  expect(windowText(facts.window)).toBe('1440 × 900 at 2× (screen 1728 × 1117)')
})

it('states a screenshot by its pixel size and a recording by its length', () => {
  expect(artifactText(png)).toBe('1240 × 480 pixels')
  expect(artifactText(video)).toBe('6 seconds')
})

it('rounds a recording to whole seconds and says one second in the singular', () => {
  expect(artifactText({ ...video, ms: 1200 })).toBe('1 second')
  expect(artifactText({ ...video, ms: 900 })).toBe('1 second')
  expect(artifactText({ ...video, ms: 2400 })).toBe('2 seconds')
  expect(artifactText({ ...video, ms: 59_600 })).toBe('60 seconds')
})
