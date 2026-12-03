import { b64urlToBytes, bytesToB64url, ceremonyCode, normaliseToken, tokenFromHash } from './passkey'

it('round-trips bytes through base64url', () => {
  const bytes = new Uint8Array(32)
  for (let i = 0; i < bytes.length; i += 1) bytes[i] = (i * 7) % 256
  const encoded = bytesToB64url(bytes.buffer)
  // URL-safe alphabet only, no padding.
  expect(encoded).toMatch(/^[A-Za-z0-9_-]+$/)
  const decoded = new Uint8Array(b64urlToBytes(encoded))
  expect(Array.from(decoded)).toEqual(Array.from(bytes))
})

it('normalises a pasted enrollment token', () => {
  expect(normaliseToken('  ABC123 ')).toBe('abc123')
  expect(normaliseToken('#enroll=abc123')).toBe('abc123')
  expect(normaliseToken('enroll=abc123')).toBe('abc123')
  // A pasted full URL contributes only its fragment.
  expect(normaliseToken('http://localhost:8080/#enroll=abc123')).toBe('abc123')
})

it('reads a token only from an #enroll= fragment', () => {
  expect(tokenFromHash('#enroll=DEADbeef')).toBe('deadbeef')
  expect(tokenFromHash('#enroll=%zz')).toBe('%zz')
  expect(tokenFromHash('#other=1')).toBeNull()
  expect(tokenFromHash('')).toBeNull()
})

it('maps DOMException names onto the code vocabulary', () => {
  expect(ceremonyCode(new DOMException('x', 'NotAllowedError'))).toBe('not_allowed')
  expect(ceremonyCode(new DOMException('x', 'InvalidStateError'))).toBe('already_registered')
  expect(ceremonyCode(new DOMException('x', 'SecurityError'))).toBe('origin_mismatch')
  expect(ceremonyCode(new Error('boom'))).toBe('ceremony_failed')
})
