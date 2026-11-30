/**
 * Path rules for the files panel. The panel only ever offers paths inside
 * the session's working directory: every path it asks for passes `inside`.
 */

/** Collapses `//`, `.` and `..`; keeps a leading `/`. A `..` above the top stays as `..`. */
export function normalise(path: string): string {
  const abs = path.startsWith('/')
  const out: string[] = []
  for (const part of path.split('/')) {
    if (part === '' || part === '.') continue
    if (part === '..' && out.length > 0 && out[out.length - 1] !== '..') out.pop()
    else if (part === '..' && abs) out.push('..')
    else out.push(part)
  }
  return (abs ? '/' : '') + out.join('/')
}

/** Whether `path` is the session folder `root` or somewhere under it. */
export function inside(root: string, path: string): boolean {
  if (!root.startsWith('/') || !path.startsWith('/')) return false
  const r = normalise(root), p = normalise(path)
  if (r.split('/').includes('..') || p.split('/').includes('..')) return false
  return p === r || p.startsWith(r === '/' ? '/' : `${r}/`)
}

/** The path of entry `name` in `folder`, or null if that would leave the session folder. */
export function childPath(root: string, folder: string, name: string): string | null {
  if (!name || name === '.' || name === '..' || name.includes('/') || name.includes('\0')) return null
  const path = `${normalise(folder)}/${name}`
  return inside(root, path) ? path : null
}

export type Crumb = { name: string; path: string }

/** Each folder from the session folder down to `folder`. */
export function crumbs(root: string, folder: string): Crumb[] {
  const r = normalise(root)
  const first: Crumb = { name: r.split('/').pop() || r, path: r }
  if (!inside(r, folder)) return [first]
  const rest = normalise(folder).slice(r.length).split('/').filter(Boolean)
  const out = [first]
  for (const name of rest) out.push({ name, path: `${out[out.length - 1]!.path}/${name}` })
  return out
}
