import { buildSchedule, DEFAULT_CHOICE, describeSchedule, readChoice, scheduleProblem, timeProblem, type HelperChoice } from './cron'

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

it('names the part of the schedule that is out of range', () => {
  expect(scheduleProblem('0 25 * * *')).toBe('Hour must be between 0 and 23. The second part is the hour, and it is 25.')
  expect(scheduleProblem('0 3 0 * *')).toMatch(/^Day of the month must be between 1 and 31/)
  expect(scheduleProblem('0 3 * 13 *')).toMatch(/^Month must be between 1 and 12/)
  expect(scheduleProblem('60 3 * * *')).toMatch(/^Minute must be between 0 and 59/)
  expect(scheduleProblem('0 3 * * 1-9')).toMatch(/^Day of the week must be between 0 and 7.*it is 9\.$/)
})

it('accepts what the scheduler runs: lists, ranges and steps', () => {
  for (const ok of ['0 3 * * *', '*/15 * * * *', '0 9-17/2 * * 1-5', '0,30 8 1,15 * *', '0 0 * * 7', '@daily']) {
    expect(scheduleProblem(ok)).toBeNull()
  }
})

it('explains a schedule with the wrong shape', () => {
  expect(scheduleProblem('  ')).toBe('Add a schedule.')
  expect(scheduleProblem('0 3 * *')).toMatch(/five parts.*This has 4\./)
  expect(scheduleProblem('0 3 * * MON')).toMatch(/fifth part is the day of the week\. Use only digits/)
  expect(scheduleProblem('0 5-3 * * *')).toMatch(/runs backwards/)
  expect(scheduleProblem('*/0 * * * *')).toMatch(/1 or more/)
  expect(scheduleProblem('0 3- * * *')).toMatch(/isn't a number/)
})

it('the helper writes the schedule its words describe', () => {
  const at = (often: HelperChoice['often'], time: string, more: Partial<HelperChoice> = {}) => buildSchedule({ ...DEFAULT_CHOICE, often, time, ...more })
  expect(at('day', '03:00')).toBe('0 3 * * *')
  expect(at('weekdays', '8:30')).toBe('30 8 * * 1-5')
  expect(at('week', '08:00', { weekday: 0 })).toBe('0 8 * * 0')
  expect(at('month', '09:15', { monthDay: 31 })).toBe('15 9 31 * *')
  expect(at('hours', '00:05', { everyHours: 4 })).toBe('5 */4 * * *')
  expect(at('day', '24:00')).toBeNull()
  expect(at('day', '3pm')).toBeNull()
  for (const c of [at('day', '03:00'), at('weekdays', '8:30'), at('week', '08:00', { weekday: 0 }), at('month', '09:15', { monthDay: 31 }), at('hours', '00:05', { everyHours: 4 })]) {
    expect(describeSchedule(c!)).not.toBeNull()
    expect(buildSchedule(readChoice(c!)!)).toBe(c)
  }
})

it('the helper opens on the form only for schedules it could have written', () => {
  expect(readChoice('0 3 * * *')).toMatchObject({ often: 'day', time: '03:00' })
  expect(readChoice('0 3 * 6 *')).toBeNull()
  expect(readChoice('0 9-17 * * *')).toBeNull()
  expect(timeProblem('3:00')).toBeNull()
  expect(timeProblem('25:00')).toMatch(/24-hour/)
})
