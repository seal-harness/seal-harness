import type { FileEntry } from '../api/files'
import type { HttpRequest, HttpResponse } from '../ports'
import { createFakePorts } from '../connection/fakePorts'
import { openFolderTree, treeNodes, type TreeNode } from './tree'

const dir = (name: string): FileEntry => ({ name, isDir: true, isSymlink: false, size: null, mtime: null })
const file = (name: string): FileEntry => ({ name, isDir: false, isSymlink: false, size: 1, mtime: null })
const link = (name: string): FileEntry => ({ name, isDir: false, isSymlink: true, size: 4, mtime: null })

const FOLDERS: Record<string, FileEntry[]> = {
  '/': [dir('srv'), dir('home'), file('vmlinuz'), dir('.snap')],
  '/home': [dir('user')],
  '/home/user': [dir('src'), file('a.md'), dir('.ssh'), link('current'), dir('..'), dir('a/b')],
  '/home/user/src': [file('main.ts')],
  '/home/user/.ssh': [file('config')],
  '/srv': [],
}

function host(folders = FOLDERS, store?: ReturnType<typeof createFakePorts>) {
  const f = store ?? createFakePorts()
  f.answerHttp((req: HttpRequest): HttpResponse => {
    const path = new URL(req.path, 'http://x').searchParams.get('path') ?? ''
    const entries = folders[path]
    return entries ? { status: 200, body: { path, entries, truncated: false, warning: null } } : { status: 500, body: { error: 'exec error: secret' } }
  })
  return f
}

const flush = () => new Promise<void>((r) => setTimeout(r, 0))
const asked = (f: ReturnType<typeof createFakePorts>) => f.requests.map((r) => new URL(r.path, 'http://x').searchParams.get('path'))
/** The tree as lines: two spaces per level, `+`/`-` for a closed/open folder, `@` a link, `!` failed. */
function lines(nodes: TreeNode[], depth = 0): string[] {
  return nodes.flatMap((n) => {
    const mark = n.kind === 'folder' ? (n.expanded ? '-' : '+') : n.kind === 'link' ? '@' : ' '
    const own = `${'  '.repeat(depth)}${mark}${n.name}${n.selected ? ' *' : ''}${n.status === 'failed' ? ' !' : n.status === 'loading' ? ' …' : ''}`
    return [own, ...(n.children ? lines(n.children, depth + 1) : [])]
  })
}

it('is rooted at /, lists it once, and shows folders first; hidden names only on request; names that would escape never', async () => {
  const f = host()
  const t = openFolderTree(f.ports)
  t.start()
  await flush()
  expect(asked(f)).toEqual(['/'])
  expect(lines(treeNodes(t.get(), { showHidden: false, selected: null }))).toEqual(['+home', '+srv', ' vmlinuz'])
  expect(lines(treeNodes(t.get(), { showHidden: true, selected: null }))).toEqual(['+.snap', '+home', '+srv', ' vmlinuz'])
})

it('opens the folders above the address, but never one the person closed; the address itself is marked', async () => {
  const f = host()
  const t = openFolderTree(f.ports)
  t.start()
  t.follow('/home/user/src/main.ts')
  await flush()
  await flush()
  expect(lines(treeNodes(t.get(), { showHidden: false, selected: '/home/user/src/main.ts' }))).toEqual([
    '-home', '  -user', '    -src', '       main.ts *', '     a.md', '    @current', '+srv', ' vmlinuz',
  ])
  t.toggle('/home/user')
  t.follow('/home/user/a.md')
  expect(lines(treeNodes(t.get(), { showHidden: false, selected: null }))).toEqual(['-home', '  +user', '+srv', ' vmlinuz'])
  // Opening it again by hand clears that; closing one above keeps it closed however the address moves.
  t.toggle('/home/user')
  t.toggle('/home')
  t.follow('/home/user/src/main.ts')
  expect(lines(treeNodes(t.get(), { showHidden: false, selected: null }))[0]).toBe('+home')
  t.toggle('/home')
  expect(lines(treeNodes(t.get(), { showHidden: false, selected: null })).slice(0, 2)).toEqual(['-home', '  -user'])
})

it('lists a folder the first time it is opened, and only folders reached through real folders; a link is never listed', async () => {
  const f = host()
  const t = openFolderTree(f.ports)
  t.start()
  await flush()
  t.toggle('/srv')
  expect(lines(treeNodes(t.get(), { showHidden: false, selected: null }))).toContain('-srv …')
  await flush()
  expect(lines(treeNodes(t.get(), { showHidden: false, selected: null }))).toContain('-srv')
  t.toggle('/srv')
  t.toggle('/srv')
  await flush()
  expect(asked(f).filter((p) => p === '/srv')).toHaveLength(1)
  // An address through a link opens what lies above the link, and lists nothing beyond it.
  t.follow('/home/user/current/deep/x')
  await flush()
  await flush()
  expect(asked(f)).not.toContain('/home/user/current')
  expect(asked(f)).not.toContain('/home/user/current/deep')
})

it('a hidden folder above the address is not listed while hidden files are not shown', async () => {
  const f = host()
  const t = openFolderTree(f.ports)
  t.start()
  t.follow('/home/user/.ssh/config')
  await flush()
  await flush()
  await flush()
  expect(asked(f)).not.toContain('/home/user/.ssh')
  t.setShowHidden(true)
  await flush()
  expect(asked(f)).toContain('/home/user/.ssh')
})

it('a folder that fails to list says so and can be tried again; Refresh lists every open folder again', async () => {
  const folders = { ...FOLDERS }
  delete folders['/srv']
  const f = host(folders)
  const t = openFolderTree(f.ports)
  t.start()
  await flush()
  t.toggle('/srv')
  await flush()
  expect(lines(treeNodes(t.get(), { showHidden: false, selected: null }))).toContain('-srv !')
  host(FOLDERS, f)
  t.retry('/srv')
  await flush()
  expect(lines(treeNodes(t.get(), { showHidden: false, selected: null }))).toContain('-srv')
  const before = f.requests.length
  t.refresh()
  await flush()
  expect(asked(f).slice(before).sort()).toEqual(['/', '/srv'])
})

it('remembers open and closed folders for this tab, and ignores a damaged record', async () => {
  const f = host()
  const t = openFolderTree(f.ports)
  t.start()
  t.toggle('/home')
  t.follow('/home/user/src/main.ts')
  t.toggle('/home/user/src')
  await flush()
  const again = openFolderTree(f.ports)
  again.start()
  await flush()
  await flush()
  expect(lines(treeNodes(again.get(), { showHidden: false, selected: null })).slice(0, 3)).toEqual(['-home', '  -user', '    +src'])

  f.ports.tabStore.set('seal.files.tree', '{"expanded":[1,"../x","/ok"],"collapsed":"nope"}')
  const damaged = openFolderTree(f.ports)
  expect(damaged.get().expanded).toEqual(['/ok'])
  expect(damaged.get().collapsed).toEqual([])
  f.ports.tabStore.set('seal.files.tree', 'not json')
  expect(openFolderTree(f.ports).get().expanded).toEqual([])
})
