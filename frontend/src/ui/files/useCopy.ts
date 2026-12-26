import { useState } from 'react'
import { copyText } from '../platform/clipboard'

/** Copies a path; `said` is what to tell the person afterwards, for that path only. */
export function useCopy(path: string) {
  const [result, setResult] = useState<{ path: string; ok: boolean } | null>(null)
  const copy = async () => setResult({ path, ok: await copyText(path) })
  const said = result?.path === path ? (result.ok ? 'Path copied.' : "Couldn't copy: the browser refused.") : ''
  return { copy, said }
}
