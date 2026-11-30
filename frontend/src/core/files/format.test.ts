import { formatModified, formatSize } from './format'

it('gives sizes in B, kB and MB', () => {
  expect([0, 999, 2100, 6_400_000, null].map(formatSize)).toEqual(['0 B', '999 B', '2.1 kB', '6.4 MB', ''])
})

it('says when a file changed: today with the time, else days ago', () => {
  const now = new Date(2026, 10, 30, 15, 0).getTime()
  expect(formatModified(now, new Date(2026, 10, 30, 14, 8).toISOString())).toBe('Today 14:08')
  expect(formatModified(now, new Date(2026, 10, 29, 23, 0).toISOString())).toBe('Yesterday')
  expect(formatModified(now, new Date(2026, 10, 25, 9, 0).toISOString())).toBe('5 days ago')
  expect(formatModified(now, null)).toBe('')
  expect(formatModified(now, 'not a time')).toBe('')
})
