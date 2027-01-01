import { afterEach, describe, expect, it, vi } from 'vitest'
import { displaySupport, refusalOf } from './displayCapture'

/**
 * The shared display-capture gate and refusal mapping, in a real browser:
 * `isSecureContext` and `getDisplayMedia` are what these read.
 */

const realGetDisplayMedia = navigator.mediaDevices?.getDisplayMedia

/**
 * Put the real `getDisplayMedia` back with the descriptor it had. `defineProperty`
 * with a value but no `writable` creates a NON-writable property, so a later
 * assignment would throw in strict mode — the `clipboard.test.ts:8-20` idiom.
 */
function restoreGetDisplayMedia(): void {
  Object.defineProperty(navigator.mediaDevices, 'getDisplayMedia', {
    configurable: true,
    writable: true,
    value: realGetDisplayMedia,
  })
}

afterEach(() => {
  vi.restoreAllMocks()
  restoreGetDisplayMedia()
})

describe('displaySupport', () => {
  it('reports insecure when the page is not a secure context', () => {
    vi.spyOn(window, 'isSecureContext', 'get').mockReturnValue(false)
    expect(displaySupport()).toBe('insecure')
  })

  it('reports unsupported when the browser has no getDisplayMedia', () => {
    Object.defineProperty(navigator.mediaDevices, 'getDisplayMedia', { configurable: true, writable: true, value: undefined })
    expect(displaySupport()).toBe('unsupported')
  })

  it('reports ok when both exist, with the real API restored between tests', () => {
    expect(typeof navigator.mediaDevices.getDisplayMedia).toBe('function')
    expect(displaySupport()).toBe('ok')
  })
})

describe('refusalOf', () => {
  it('calls a dismissed picker and a refused permission the same', () => {
    for (const name of ['NotAllowedError', 'AbortError']) {
      expect(refusalOf(Object.assign(new Error('no'), { name }))).toBe('dismissed')
    }
  })

  it('calls anything else a failure, including a policy block', () => {
    for (const name of ['NotReadableError', 'SecurityError', 'TypeError', undefined]) {
      expect(refusalOf(name === undefined ? null : Object.assign(new Error('no'), { name }))).toBe('failed')
    }
  })

  it('never keeps the browser own words, which can name the picked window', () => {
    const e = Object.assign(new Error('Permission denied: picked "My Secret Window"'), { name: 'NotAllowedError' })
    expect(refusalOf(e)).toBe('dismissed')
  })
})
