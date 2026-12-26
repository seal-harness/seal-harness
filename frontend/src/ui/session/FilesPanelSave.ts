import type { Result } from '../../core/api/client'
import { downloadFile } from '../../core/api/files'
import type { Ports } from '../../core/ports'
import { browserPorts, saveBytes } from '../platform/browserPorts'

/**
 * Saves a file through today's download route: a request first, so a
 * refusal is shown as one, then the bytes are handed to the browser as a
 * download. Never a plain link.
 */
export function saveFileWith(ports: Ports, save: (name: string, bytes: Blob) => void) {
  return async (path: string): Promise<Result<{ truncated: boolean }>> => {
    const r = await downloadFile(ports, path)
    if (!r.ok) return r
    const name = path.split('/').pop() || 'download'
    save(r.value.truncated ? `${name}.partial` : name, r.value.bytes)
    return { ok: true, value: { truncated: r.value.truncated } }
  }
}

export const saveFile = saveFileWith(browserPorts, saveBytes)
