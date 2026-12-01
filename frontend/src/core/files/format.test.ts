import { formatFileSize, formatFileTime, formatModified, formatSize, partialName } from './format'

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

it('a change time in the future is never "Today": it is given as a date', () => {
  const now = new Date(2026, 10, 30, 15, 0).getTime()
  const later = new Date(2026, 11, 3, 9, 0)
  expect(formatModified(now, later.toISOString())).toBe(later.toLocaleString())
  const laterToday = new Date(2026, 10, 30, 18, 0)
  expect(formatModified(now, laterToday.toISOString())).toBe(laterToday.toLocaleString())
})

it('on the Files page, sizes count in 1024s as KB, MB and GB, and times are the full local date and time', () => {
  expect([0, 1023, 1024, 2100, 131_072, 33_554_432, 268_435_456, 3_200_000_000, null].map(formatFileSize))
    .toEqual(['0 B', '1023 B', '1.0 KB', '2.1 KB', '128.0 KB', '32.0 MB', '256.0 MB', '3.0 GB', ''])
  const t = new Date(2026, 10, 30, 14, 8)
  expect(formatFileTime(t.toISOString())).toBe(t.toLocaleString())
  expect(formatFileTime(null)).toBe('')
  expect(formatFileTime('not a time')).toBe('')
})

it('a partial download is named with how much of how much it holds, in the units the Files page shows', () => {
  expect(partialName('data.bin', 268_435_456, 3_200_000_000)).toBe('data.bin.256.0 MB-of-3.0 GB.partial')
  expect(partialName('a', 1536, 4096)).toBe('a.1.5 KB-of-4.0 KB.partial')
})
