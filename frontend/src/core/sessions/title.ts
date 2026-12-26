/**
 * What saving a typed session title changes: the new title, or `null` to
 * clear it (Seal names the session again); nothing when it is unchanged.
 */
export function titleChange(typed: string, current: string | null): { description: string | null } | null {
  const next = typed.trim()
  if (next === (current ?? '').trim()) return null
  return { description: next || null }
}
