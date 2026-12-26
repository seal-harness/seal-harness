import { createFakePorts } from '../connection/fakePorts'
import { obj, str } from '../decode'
import { createSettingsDrafts, driftOf } from './drafts'

const fields = obj({ body: str })

it('a draft belongs to one item, survives a reload of the page and is never written by opening', () => {
  const { ports } = createFakePorts()
  const writes: string[] = []
  const set = ports.tabStore.set
  ports.tabStore.set = (k, v) => { writes.push(k); set(k, v) }
  const first = createSettingsDrafts(ports.tabStore, 'skills', fields)
  expect(writes).toEqual([])
  first.set('a', { body: 'line one\nline two' })
  const again = createSettingsDrafts(ports.tabStore, 'skills', fields)
  expect(again.get().items).toEqual({ a: { body: 'line one\nline two' } })
  expect(createSettingsDrafts(ports.tabStore, 'agents', fields).get().items).toEqual({})
  again.set('a', null)
  expect(createSettingsDrafts(ports.tabStore, 'skills', fields).get().items).toEqual({})
})

it('keeps the draft on the page and says so when the tab refuses to store it', () => {
  const { ports } = createFakePorts()
  ports.tabStore.set = () => { throw new Error('full') }
  const drafts = createSettingsDrafts(ports.tabStore, 'skills', fields)
  drafts.set('a', { body: 'x' })
  expect(drafts.get()).toMatchObject({ items: { a: { body: 'x' } }, kept: false })
})

it('ignores a damaged stored draft', () => {
  const { ports } = createFakePorts()
  ports.tabStore.set('seal.settings.skills.drafts', '{"a":{"body":1},"b":{"body":"ok"}}')
  expect(createSettingsDrafts(ports.tabStore, 'skills', fields).get().items).toEqual({ b: { body: 'ok' } })
  ports.tabStore.set('seal.settings.skills.drafts', 'not json')
  expect(createSettingsDrafts(ports.tabStore, 'skills', fields).get().items).toEqual({})
})

it('keeps the version a draft started from until the draft goes, across reloads of the page', () => {
  const { ports } = createFakePorts()
  const drafts = createSettingsDrafts(ports.tabStore, 'skills', fields)
  drafts.set('a', { body: 'mine 1' }, { body: 'stored' })
  drafts.set('a', { body: 'mine 2' }, { body: 'stored later' })
  expect(drafts.get().bases).toEqual({ a: { body: 'stored' } })
  expect(createSettingsDrafts(ports.tabStore, 'skills', fields).get().bases).toEqual({ a: { body: 'stored' } })
  drafts.rebase('a', { body: 'theirs' })
  expect(drafts.get().bases).toEqual({ a: { body: 'theirs' } })
  drafts.set('a', null)
  expect(createSettingsDrafts(ports.tabStore, 'skills', fields).get().bases).toEqual({})
  drafts.rebase('a', { body: 'no draft' })
  expect(drafts.get().bases).toEqual({})
})

describe('driftOf', () => {
  type F = { body: string }
  const same = (a: F, b: F) => a.body === b.body
  const f = (body: string): F => ({ body })
  it('is none without a draft, or while the stored item is the one the draft started from', () => {
    expect(driftOf(undefined, f('x'), f('y'), same)).toBe('none')
    expect(driftOf(f('mine'), f('x'), f('x'), same)).toBe('none')
  })
  it('is changed when the stored item moved on from the draft\'s start', () => {
    expect(driftOf(f('mine'), f('x'), f('theirs'), same)).toBe('changed')
  })
  it('is none when the change elsewhere is the same as the draft', () => {
    expect(driftOf(f('mine'), f('x'), f('mine'), same)).toBe('none')
  })
  it('is unknown when the draft has no known start', () => {
    expect(driftOf(f('mine'), undefined, f('x'), same)).toBe('unknown')
  })
})
