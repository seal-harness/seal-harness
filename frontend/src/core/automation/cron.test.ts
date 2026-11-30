import { describeSchedule } from './cron'

it('reads the common schedule shapes in plain words', () => {
  expect(describeSchedule('0 3 * * *')).toBe('Every day at 03:00')
  expect(describeSchedule(' 30  8 * * 1-5 ')).toBe('Every weekday at 08:30')
  expect(describeSchedule('0 8 * * 1')).toBe('Every Monday at 08:00')
  expect(describeSchedule('0 8 * * 0')).toBe('Every Sunday at 08:00')
  expect(describeSchedule('0 9 1 * *')).toBe('On the 1st of every month at 09:00')
  expect(describeSchedule('0 9 22 * *')).toBe('On the 22nd of every month at 09:00')
  expect(describeSchedule('0 9 12 * *')).toBe('On the 12th of every month at 09:00')
  expect(describeSchedule('15 */6 * * *')).toBe('Every 6 hours, at 15 minutes past')
  expect(describeSchedule('5 * * * *')).toBe('Every hour at 05 minutes past')
  expect(describeSchedule('*/10 * * * *')).toBe('Every 10 minutes')
})

it('gives no reading for other shapes, so they are shown as written', () => {
  expect(describeSchedule('0 3 * 6 *')).toBeNull()
  expect(describeSchedule('0 3 1 * 1')).toBeNull()
  expect(describeSchedule('0 25 * * *')).toBeNull()
  expect(describeSchedule('@daily')).toBeNull()
  expect(describeSchedule('0 3 * *')).toBeNull()
})
