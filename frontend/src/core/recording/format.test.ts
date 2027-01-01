import { fileName } from './format'

it('names a recording after the moment it started, in local time', () => {
  const at = new Date(2026, 11, 7, 14, 2, 33).getTime()
  expect(fileName(at, 'video', 'video/webm')).toBe('seal-recording-2026-12-07-140233.webm')
})

it('names a screenshot after the moment it was taken, with a png suffix', () => {
  const at = new Date(2026, 11, 7, 14, 2, 33).getTime()
  expect(fileName(at, 'image', 'image/png')).toBe('seal-screenshot-2026-12-07-140233.png')
})

it('pads every field, so names sort in time order', () => {
  const at = new Date(2026, 0, 5, 9, 8, 7).getTime()
  expect(fileName(at, 'video', 'video/webm;codecs=vp9')).toBe('seal-recording-2026-01-05-090807.webm')
  expect(fileName(at, 'image', 'image/png')).toBe('seal-screenshot-2026-01-05-090807.png')
})

it('keeps the kind\'s own suffix for a type it does not recognise, rather than inventing one', () => {
  const at = new Date(2026, 5, 9, 0, 0, 0).getTime()
  expect(fileName(at, 'video', 'video/mp4')).toBe('seal-recording-2026-06-09-000000.webm')
  expect(fileName(at, 'video', '')).toBe('seal-recording-2026-06-09-000000.webm')
  expect(fileName(at, 'image', 'image/jpeg')).toBe('seal-screenshot-2026-06-09-000000.png')
  expect(fileName(at, 'image', '')).toBe('seal-screenshot-2026-06-09-000000.png')
})

it('bounded property: no type value can put a separator or a parent reference in the name', () => {
  const start = new Date(2026, 0, 1).getTime()
  const types = ['image/png', 'video/webm', '../../etc/passwd', '/', '\\', 'video/webm;..', '.png', 'image/../../x', '']
  for (let i = 0; i < 200; i++) {
    for (const kind of ['image', 'video'] as const) {
      const name = fileName(start + i * 86_400_000, kind, types[i % types.length]!)
      expect(name).not.toContain('/')
      expect(name).not.toContain('\\')
      expect(name).not.toContain('..')
      expect(name).toMatch(kind === 'image' ? /^seal-screenshot-\d{4}-\d{2}-\d{2}-\d{6}\.png$/ : /^seal-recording-\d{4}-\d{2}-\d{2}-\d{6}\.webm$/)
    }
  }
})
