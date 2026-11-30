import { createFakePorts } from '../connection/fakePorts'
import { obj, str } from '../decode'
import { createSettingsDrafts } from './drafts'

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
  expect(drafts.get()).toEqual({ items: { a: { body: 'x' } }, kept: false })
})

it('ignores a damaged stored draft', () => {
  const { ports } = createFakePorts()
  ports.tabStore.set('seal.settings.skills.drafts', '{"a":{"body":1},"b":{"body":"ok"}}')
  expect(createSettingsDrafts(ports.tabStore, 'skills', fields).get().items).toEqual({ b: { body: 'ok' } })
  ports.tabStore.set('seal.settings.skills.drafts', 'not json')
  expect(createSettingsDrafts(ports.tabStore, 'skills', fields).get().items).toEqual({})
})
