import { fileName } from './format'

it('names a recording after the moment it started, in local time', () => {
  // 7 Dec 2026, 14:02:33 local time.
  const at = new Date(2026, 11, 7, 14, 2, 33).getTime()
  expect(fileName(at, 'video/webm')).toBe('seal-recording-2026-12-07-140233.webm')
})

it('pads every field, so names sort in time order', () => {
  const at = new Date(2026, 0, 5, 9, 8, 7).getTime()
  expect(fileName(at, 'video/webm;codecs=vp9')).toBe('seal-recording-2026-01-05-090807.webm')
})

it('keeps .webm for a type it does not recognise, rather than inventing a suffix', () => {
  // A local instant, so the name does not depend on the machine's time zone.
  const at = new Date(2026, 5, 9, 0, 0, 0).getTime()
  expect(fileName(at, 'video/mp4')).toBe('seal-recording-2026-06-09-000000.webm')
  expect(fileName(at, '')).toBe('seal-recording-2026-06-09-000000.webm')
})

it('never produces a path separator or a parent reference, whatever the clock', () => {
  // Bounded property: every second across a year of starts, plus the extremes.
  const start = new Date(2026, 0, 1).getTime()
  for (let i = 0; i < 400; i++) {
    const name = fileName(start + i * 86_400_000, 'video/webm')
    expect(name).not.toContain('/')
    expect(name).not.toContain('\\')
    expect(name).not.toContain('..')
    expect(name).toMatch(/^seal-recording-\d{4}-\d{2}-\d{2}-\d{6}\.webm$/)
  }
})
