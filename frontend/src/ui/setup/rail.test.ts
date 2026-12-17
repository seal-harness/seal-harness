import { progress, setupRail } from './rail'

// The progress bar is the wizard's only step-count signal besides the eyebrow,
// and the eyebrows are only visible in screenshot scenes, so these pure cases
// are what keeps a stale bar from shipping.

const TITLES = [
  'Protect this page', 'Create your vault', 'Choose a provider', 'Add a repository', 'Add a machine',
]
const IDS = ['passkey', 'vault', 'provider', 'repository', 'machines']

it('draws one cell per step, and there are five', () => {
  expect(progress(1)).toEqual(['on', 'off', 'off', 'off', 'off'])
  expect(progress(2)).toEqual(['on', 'on', 'off', 'off', 'off'])
  expect(progress(5)).toEqual(['on', 'on', 'on', 'on', 'on'])
})

it('is five cells long however it is asked', () => {
  expect(progress(3)).toHaveLength(5)
  expect(progress(5)).toHaveLength(5)
  // A step past the end is not a sixth cell; the wizard has five.
  expect(progress(6)).toHaveLength(5)
})

it('marks the failing step rather than always the last one', () => {
  expect(progress(5, true)).toEqual(['on', 'on', 'on', 'on', 'bad'])
  expect(progress(2, true)).toEqual(['on', 'bad', 'off', 'off', 'off'])
})

it('names the five steps, and the optional two say so', () => {
  const rail = setupRail('repository', {})
  expect(rail.map((r) => r.state)).toEqual(['done', 'done', 'done', 'current', 'todo'])
  expect(rail.map((r) => r.title)).toEqual(TITLES)
  expect(rail[3]?.hint).toBe('You are here')
  // A step not yet reached says what it is: both optional steps read so.
  expect(rail[4]?.hint).toBe('Optional')
})

it('has no Connect it step: choosing a provider and connecting it are one task', () => {
  const titles = setupRail('done', {}).map((r) => r.title)
  expect(titles).not.toContain('Connect it')
  expect(setupRail('provider', {}).map((r) => r.id)).toEqual(IDS)
})

it('carries each step’s id, so a back link can name its target', () => {
  expect(setupRail('vault', {}).map((r) => r.id)).toEqual(IDS)
})

it('a completed step shows its hint, and a skipped optional step is not called Done', () => {
  const rail = setupRail('done', { repository: { hint: 'Not set up', tone: 'faint' } })
  expect(rail[3]?.hint).toBe('Not set up')
  expect(setupRail('done', {})[3]?.hint).toBe('Done')
})
