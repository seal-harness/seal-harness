import { childPath, crumbs, inside, normalise } from './paths'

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
