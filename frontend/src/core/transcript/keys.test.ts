import { describe, expect, it } from 'vitest'
import { readingKey, stepRow } from './keys'

const none = { ctrl: false, alt: false, meta: false }

describe('keyboard reading', () => {
  it('maps the reading keys', () => {
    expect(['ArrowDown', 'ArrowUp', 'Home', 'End', 'PageUp', 'PageDown', 'q', 'Y'].map((k) => readingKey(k, none, false))).toEqual([
      'next', 'previous', 'first', 'last', 'pageUp', 'pageDown', 'question', 'mine',
    ])
  })

  it('never takes a key while typing or with a modifier', () => {
    expect(readingKey('ArrowDown', none, true)).toBeNull()
    expect(readingKey('q', { ...none, ctrl: true }, false)).toBeNull()
    expect(readingKey('End', { ...none, meta: true }, false)).toBeNull()
    expect(readingKey('x', none, false)).toBeNull()
  })

  it('steps between rows and stays at the ends', () => {
    const keys = ['a', 'b', 'c']
    expect(stepRow(keys, 'b', 1)).toBe('c')
    expect(stepRow(keys, 'c', 1)).toBe('c')
    expect(stepRow(keys, 'a', -1)).toBe('a')
    expect(stepRow(keys, null, -1)).toBe('c')
  })
})
