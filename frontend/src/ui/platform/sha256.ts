import { sha256Hex } from '../../core/files/sha256'

/** The SHA-256 of a blob as lower-case hex: the browser's own where the page may use it, plain code otherwise. */
export async function sha256OfBlob(bytes: Blob): Promise<string> {
  const buf = await bytes.arrayBuffer()
  const subtle = globalThis.crypto?.subtle
  if (!subtle) return sha256Hex(new Uint8Array(buf))
  const digest = new Uint8Array(await subtle.digest('SHA-256', buf))
  return Array.from(digest, (b) => b.toString(16).padStart(2, '0')).join('')
}
