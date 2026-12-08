import { progress, setupRail } from './rail'

// The progress bar is the wizard's only step-count signal besides the eyebrow,
// and the eyebrows are only visible in screenshot scenes, so these pure cases
// are what keeps a stale five-slot bar from shipping.

it('draws one cell per step, and there are four', () => {
  expect(progress(1)).toEqual(['on', 'off', 'off', 'off'])
  expect(progress(2)).toEqual(['on', 'on', 'off', 'off'])
  expect(progress(4)).toEqual(['on', 'on', 'on', 'on'])
})

it('is four cells long however it is asked', () => {
  expect(progress(3)).toHaveLength(4)
  expect(progress(4)).toHaveLength(4)
  // A step past the end is not a fifth cell; the wizard has four.
  expect(progress(5)).toHaveLength(4)
})

it('marks the failing step rather than always the last one', () => {
  expect(progress(4, true)).toEqual(['on', 'on', 'on', 'bad'])
  expect(progress(2, true)).toEqual(['on', 'bad', 'off', 'off'])
})

it('names the four steps, and the optional one says so', () => {
  const rail = setupRail('repository', {})
  expect(rail.map((r) => r.state)).toEqual(['done', 'done', 'done', 'current'])
  expect(rail.map((r) => r.title)).toEqual([
    'Protect this page', 'Create your vault', 'Choose a provider', 'Add a repository',
  ])
  // A pending optional step's hint is where the person learns it is optional.
  expect(rail[3]?.hint).toBe('You are here')
})

it('has no Connect it step: choosing a provider and connecting it are one task', () => {
  const titles = setupRail('done', {}).map((r) => r.title)
  expect(titles).not.toContain('Connect it')
  expect(setupRail('provider', {}).map((r) => r.id)).toEqual(['passkey', 'vault', 'provider', 'repository'])
})

it('carries each step’s id, so a back link can name its target', () => {
  expect(setupRail('vault', {}).map((r) => r.id)).toEqual(['passkey', 'vault', 'provider', 'repository'])
})

it('a completed step shows its hint, and a skipped optional step is not called Done', () => {
  const rail = setupRail('done', { repository: { hint: 'Not set up', tone: 'faint' } })
  expect(rail[3]?.hint).toBe('Not set up')
  expect(setupRail('done', {})[3]?.hint).toBe('Done')
})
