import { childPath, collapseCrumbs, crumbs, inside, normalise, parent } from './paths'

const ROOT = '/home/me/.cache/seal/workdirs/s1'

it('a path is inside the session folder only when it is the folder or under it, after .. and . are applied', () => {
  expect(inside(ROOT, ROOT)).toBe(true)
  expect(inside(ROOT, `${ROOT}/src/Seal`)).toBe(true)
  expect(inside(ROOT, `${ROOT}/src/../README.md`)).toBe(true)
  expect(inside(ROOT, `${ROOT}/..`)).toBe(false)
  expect(inside(ROOT, `${ROOT}/src/../../s2`)).toBe(false)
  expect(inside(ROOT, `${ROOT}2/x`)).toBe(false)
  expect(inside(ROOT, '/etc/passwd')).toBe(false)
  expect(inside(ROOT, 'relative/path')).toBe(false)
  expect(inside('', '/')).toBe(false)
  expect(normalise('/a//b/./c/')).toBe('/a/b/c')
})

it('an entry name becomes a child path only when it names one thing in the folder', () => {
  expect(childPath(ROOT, ROOT, 'src')).toBe(`${ROOT}/src`)
  for (const bad of ['', '.', '..', 'a/b', '../x', 'a\0b']) expect(childPath(ROOT, ROOT, bad)).toBeNull()
  expect(childPath(ROOT, '/etc', 'passwd')).toBeNull()
})

it('the breadcrumb runs from the session folder to the open folder', () => {
  expect(crumbs(ROOT, `${ROOT}/src/Seal`)).toEqual([
    { name: 's1', path: ROOT }, { name: 'src', path: `${ROOT}/src` }, { name: 'Seal', path: `${ROOT}/src/Seal` },
  ])
  expect(crumbs(ROOT, ROOT)).toEqual([{ name: 's1', path: ROOT }])
  expect(crumbs(ROOT, '/etc')).toEqual([{ name: 's1', path: ROOT }])
})

it('from the top folder, paths and crumbs have one slash between names', () => {
  expect(childPath('/', '/', 'home')).toBe('/home')
  expect(crumbs('/', '/home/user')).toEqual([{ name: '/', path: '/' }, { name: 'home', path: '/home' }, { name: 'user', path: '/home/user' }])
  expect(crumbs('/', '/')).toEqual([{ name: '/', path: '/' }])
})

it('the folder holding a path, and the top folder holds itself', () => {
  expect(parent('/home/user/a.txt')).toBe('/home/user')
  expect(parent('/home')).toBe('/')
  expect(parent('/')).toBe('/')
})

it('a long breadcrumb keeps the top and the last folders, with one step for the ones between', () => {
  const trail = crumbs('/', '/a/b/c/d/e/f')
  expect(collapseCrumbs(trail, 5).map((c) => c.name)).toEqual(['/', '…', 'd', 'e', 'f'])
  expect(collapseCrumbs(trail, 5)[1]).toEqual({ name: '…', path: '/a/b/c' })
  expect(collapseCrumbs(trail.slice(0, 5), 5)).toEqual(trail.slice(0, 5))
})
