import { describe, expect, it } from 'vitest'
import { createFakePorts } from '../connection/fakePorts'
import { readingPlace } from './position'

describe('the reading place', () => {
  it('is kept per session in this tab', () => {
    const { ports } = createFakePorts()
    readingPlace(ports.tabStore, 'a').save({ at: 'row', key: '12-user', offset: 40 })
    readingPlace(ports.tabStore, 'b').save({ at: 'end' })
    expect(readingPlace(ports.tabStore, 'a').load()).toEqual({ at: 'row', key: '12-user', offset: 40 })
    expect(readingPlace(ports.tabStore, 'b').load()).toEqual({ at: 'end' })
  })

  it('is unknown for a session never opened, and for a damaged record', () => {
    const { ports } = createFakePorts()
    expect(readingPlace(ports.tabStore, 'new').load()).toBeNull()
    ports.tabStore.set('seal.reading.x', '{"at":"row","key":3}')
    expect(readingPlace(ports.tabStore, 'x').load()).toBeNull()
  })

  it('storage that refuses the write loses only the place', () => {
    const { ports } = createFakePorts()
    ports.tabStore.set = () => {
      throw new Error('full')
    }
    expect(() => readingPlace(ports.tabStore, 'a').save({ at: 'end' })).not.toThrow()
  })
})
