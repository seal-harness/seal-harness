import { createHash } from 'node:crypto'
import { sha256Hex } from './sha256'

const node = (b: Uint8Array) => createHash('sha256').update(b).digest('hex')

it('matches the standard SHA-256 for empty, short and multi-block inputs', () => {
  const enc = new TextEncoder()
  expect(sha256Hex(new Uint8Array())).toBe('e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855')
  expect(sha256Hex(enc.encode('abc'))).toBe('ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
  for (const n of [55, 56, 63, 64, 65, 1000, 70_001]) {
    const b = Uint8Array.from({ length: n }, (_, i) => (i * 31 + 7) & 0xff)
    expect(sha256Hex(b)).toBe(node(b))
  }
})
