import { progress, setupRail } from './rail'

// The progress bar is the wizard's only step-count signal besides the eyebrow,
// and the eyebrows are only visible in screenshot scenes, so these pure cases
// are what keeps a stale four-slot bar from shipping.

it('draws one cell per step', () => {
  expect(progress(1)).toEqual(['on', 'off', 'off', 'off', 'off'])
  expect(progress(3)).toEqual(['on', 'on', 'on', 'off', 'off'])
  expect(progress(5)).toEqual(['on', 'on', 'on', 'on', 'on'])
})

it('marks the failing step rather than always the last one', () => {
  expect(progress(5, true)).toEqual(['on', 'on', 'on', 'on', 'bad'])
  expect(progress(2, true)).toEqual(['on', 'bad', 'off', 'off', 'off'])
})

it('names the five steps, and the optional one says so', () => {
  const rail = setupRail('repository', {})
  expect(rail.map((r) => r.state)).toEqual(['done', 'done', 'done', 'done', 'current'])
  expect(rail.map((r) => r.title)).toEqual([
    'Protect this page', 'Create your vault', 'Choose a provider', 'Connect it', 'Add a repository',
  ])
  // A pending optional step's hint is where the person learns it is optional.
  expect(rail[4]?.hint).toBe('You are here')
})

it('carries each step’s id, so a back link can name its target', () => {
  expect(setupRail('vault', {}).map((r) => r.id)).toEqual(['passkey', 'vault', 'provider', 'connect', 'repository'])
})

it('a completed step shows its hint, and a skipped optional step is not called Done', () => {
  const rail = setupRail('done', { repository: { hint: 'Not set up', tone: 'faint' } })
  expect(rail[4]?.hint).toBe('Not set up')
  expect(setupRail('done', {})[4]?.hint).toBe('Done')
})
