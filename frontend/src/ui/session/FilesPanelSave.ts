import type { Result } from '../../core/api/client'
import { downloadPath } from '../../core/api/files'

/**
 * Saves a file through today's download route: a request first, so a
 * refusal is shown as one, then the bytes are handed to the browser as a
 * download. Never a plain link.
 */
export async function saveFile(path: string): Promise<Result<{ truncated: boolean }>> {
  try {
    const res = await fetch(downloadPath(path), { credentials: 'same-origin' })
    if (!res.ok) {
      let message = 'Seal refused the download.'
      try { const b = await res.json() as { error?: unknown }; if (typeof b.error === 'string') message = b.error } catch { /* not JSON */ }
      return { ok: false, error: { kind: res.status >= 500 ? 'failed' : 'refused', status: res.status, message } }
    }
    const truncated = res.headers.get('X-Truncated') === 'true'
    const url = URL.createObjectURL(await res.blob())
    const name = path.split('/').pop() || 'download'
    const a = document.createElement('a')
    a.href = url
    a.download = truncated ? `${name}.partial` : name
    document.body.appendChild(a)
    a.click()
    a.remove()
    setTimeout(() => URL.revokeObjectURL(url), 10_000)
    return { ok: true, value: { truncated } }
  } catch {
    return { ok: false, error: { kind: 'unknown', message: 'Seal could not be reached.' } }
  }
}
