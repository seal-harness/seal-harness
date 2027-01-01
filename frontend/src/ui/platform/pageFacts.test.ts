import { pageFacts } from './pageFacts'

const setGlobal = (key: string, value: unknown) => {
  Object.defineProperty(window, key, { configurable: true, value })
}
const setScreen = (key: string, value: unknown) => {
  Object.defineProperty(screen, key, { configurable: true, value })
}
const setOrigin = (href: string) => window.history.replaceState(null, '', href)

it('reads the pathname only, with no host, no query and no fragment', () => {
  setOrigin('/sessions/20261207-140233-123?tab=1#enroll=SECRET')
  const f = pageFacts(1000)
  expect(f.page).toBe('/sessions/20261207-140233-123')
  expect(f.page).not.toContain('?')
  expect(f.page).not.toContain('#')
  expect(f.page).not.toContain('SECRET')
})

it('carries the instant it is given and the browser string', () => {
  Object.defineProperty(navigator, 'userAgent', { configurable: true, value: 'TestAgent/1.0' })
  const f = pageFacts(4242)
  expect(f.at).toBe(4242)
  expect(f.browser).toBe('TestAgent/1.0')
})

it('reads the window, the pixel ratio and the screen from the globals', () => {
  setGlobal('innerWidth', 1440)
  setGlobal('innerHeight', 900)
  setGlobal('devicePixelRatio', 2)
  setScreen('width', 1728)
  setScreen('height', 1117)
  expect(pageFacts(0).window).toEqual({ width: 1440, height: 900, dpr: 2, screenWidth: 1728, screenHeight: 1117 })
})

it('never reads location.href, search or hash (the pathname is the whole address)', () => {
  setOrigin('/files?path=/Users/zoe/secret#x')
  const f = pageFacts(0)
  expect(f.page).toBe('/files')
})
