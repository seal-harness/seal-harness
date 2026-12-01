import type { StartedBy } from '../api/problems'
import { causeSentence, notCoveredText, sourcesText, startedByText, timesText } from './words'

it('says how a problem started only from what was recorded, never who was there', () => {
  const all: StartedBy[] = ['web', 'schedule', 'channel', 'background', 'unknown']
  expect(all.map(startedByText)).toEqual([
    'Started in the web app',
    'Started by a schedule',
    'Started from a chat channel',
    'Started by a background agent',
    null,
  ])
  for (const s of all) expect(startedByText(s) ?? '').not.toMatch(/\byou\b|nobody|retry/i)
})

it('words a cause from its code only; an unknown code gets a fixed sentence, not its own text', () => {
  expect(causeSentence('provider-rate-limited')).toBe('The provider refused the request: too many requests')
  expect(causeSentence('interrupted')).toBe('The turn was cut off when Seal stopped')
  expect(causeSentence('reply-broke-off')).toBe('The reply broke off')
  expect(causeSentence('other:SomeException leaked text')).toBe('A failure this app does not recognise')
})

it('names only the kinds of failure the server records', () => {
  expect(sourcesText(['session', 'schedule'])).toBe('sessions and schedules')
  expect(sourcesText(['session', 'schedule'], 'or')).toBe('sessions or schedules')
  expect(sourcesText(['schedule', 'session', 'channel', 'mystery'])).toBe('sessions, schedules and channels')
  expect(notCoveredText(['session', 'schedule'])).toBe('Channel failures, repository clone failures and failures inside background agents')
  expect(notCoveredText(['session', 'schedule', 'channel'])).toBe('Repository clone failures and failures inside background agents')
})

it('never says "happened 1 times"', () => {
  expect(timesText(1)).toBeNull()
  expect(timesText(2)).toBe('happened 2 times')
})
