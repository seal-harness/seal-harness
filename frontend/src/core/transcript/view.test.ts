import { createFakePorts } from '../connection/fakePorts'
import { DEFAULT_VIEW_MODE } from './openness'
import { createViewMode, followViewMode, parseViewMode, VIEW_MODE_KEY } from './view'

it('defaults to Readable: a session with no remembered choice opens as an outline', () => {
  expect(DEFAULT_VIEW_MODE).toBe('readable')
  expect(parseViewMode(null)).toBe('readable')
})

it('reads the two valid choices', () => {
  expect(parseViewMode('readable')).toBe('readable')
  expect(parseViewMode('everything')).toBe('everything')
})

it('never inverts on garbage: anything unrecognised is Readable', () => {
  expect(parseViewMode('Everything')).toBe('readable')
  expect(parseViewMode('"everything"')).toBe('readable')
  expect(parseViewMode('{"mode":"everything"}')).toBe('readable')
  expect(parseViewMode('')).toBe('readable')
  expect(parseViewMode(' EVERYTHING ')).toBe('readable')
})

it('remembers the choice in this browser, across reads', () => {
  const fake = createFakePorts()
  const a = createViewMode(fake.ports.sharedStore)
  expect(a.get()).toBe('readable')
  a.set('everything')
  expect(a.get()).toBe('everything')
  expect(createViewMode(fake.ports.sharedStore).get()).toBe('everything')
})

it('keeps the choice for this page when the store refuses to write', () => {
  const fake = createFakePorts()
  const storage = { ...fake.ports.sharedStore, get: () => null, set: () => { throw new Error('full') } }
  const m = createViewMode({ ...storage, onChange: () => () => {} })
  expect(() => m.set('everything')).not.toThrow()
  expect(m.get()).toBe('everything')
})

it('falls back to Readable when the store cannot be read', () => {
  const fake = createFakePorts()
  const m = createViewMode({
    ...fake.ports.sharedStore,
    get: () => { throw new Error('blocked') },
    onChange: () => () => {},
  })
  expect(m.get()).toBe('readable')
})

it("follows another tab's change of the view", () => {
  const fake = createFakePorts()
  const m = createViewMode(fake.ports.sharedStore)
  const seen: string[] = []
  const stop = followViewMode(fake.ports.sharedStore, (mode) => seen.push(mode))
  m.set('readable')
  fake.changeElsewhere(VIEW_MODE_KEY, 'everything')
  expect(seen[seen.length - 1]).toBe('everything')
  stop()
})

it('ignores another tab writing something else, so a scroll does not redraw the page', () => {
  const fake = createFakePorts()
  const seen: string[] = []
  const stop = followViewMode(fake.ports.sharedStore, (mode) => seen.push(mode))
  fake.changeElsewhere('seal.lastSeen.s1', 'some-entry')
  expect(seen).toEqual([])
  stop()
})

it('treats a cleared store as Readable again', () => {
  const fake = createFakePorts()
  const m = createViewMode(fake.ports.sharedStore)
  m.set('everything')
  const seen: string[] = []
  const stop = followViewMode(fake.ports.sharedStore, (mode) => seen.push(mode))
  fake.changeElsewhere(null, null)
  expect(seen[seen.length - 1]).toBe('readable')
  stop()
})
