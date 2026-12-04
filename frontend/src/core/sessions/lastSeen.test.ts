import { describe, expect, it, vi } from 'vitest'
import { createFakePorts } from '../connection/fakePorts'
import { createLastSeen, lastSeenFor } from './lastSeen'

describe('what this browser last saw of each session', () => {
  it('is kept per session and read back by a later page', () => {
    const { ports } = createFakePorts()
    const a = createLastSeen(ports.sharedStore)
    expect(a.lastSeen('s1')).toBeNull()
    a.markSeen('s1', '12')
    a.markSeen('s2', '4')
    const later = createLastSeen(ports.sharedStore)
    expect([later.lastSeen('s1'), later.lastSeen('s2')]).toEqual(['12', '4'])
  })

  it('tells subscribers once per change', () => {
    const { ports } = createFakePorts()
    const seen = lastSeenFor(ports.sharedStore)
    const fn = vi.fn()
    seen.subscribe(fn)
    seen.markSeen('s1', '3')
    seen.markSeen('s1', '3')
    expect(fn).toHaveBeenCalledTimes(1)
    expect(seen.get()).toEqual({ s1: '3' })
    expect(lastSeenFor(ports.sharedStore)).toBe(seen)
  })

  it('storage that refuses the write still keeps it for this page', () => {
    const { ports } = createFakePorts()
    ports.sharedStore.set = () => {
      throw new Error('full')
    }
    const seen = createLastSeen(ports.sharedStore)
    seen.markSeen('s1', '9')
    expect(seen.lastSeen('s1')).toBe('9')
  })
})
