import { afterEach, expect, it } from 'vitest'
import { page } from 'vitest/browser'
import { act, cleanup, render } from '@testing-library/react'
import type { FileEntry } from '../../core/api/files'
import { createFakePorts } from '../../core/connection/fakePorts'
import { openFolderTree, type FolderTree as Tree } from '../../core/files/tree'
import { FolderTree } from './FolderTree'
import '../../styles/fonts.css'
import '../../styles/seal.css'
import '../../styles/app.css'

const dir = (name: string): FileEntry => ({ name, isDir: true, isSymlink: false, size: null, mtime: null })
const many = Array.from({ length: 200 }, (_, i) => dir(`d${String(i).padStart(3, '0')}`))
const FOLDERS: Record<string, FileEntry[]> = { '/': many, '/d150': [dir('inner')], '/d150/inner': [] }

const flush = async () => { for (let i = 0; i < 4; i++) await act(() => new Promise<void>((r) => setTimeout(r, 0))) }

function setup(): Tree {
  const f = createFakePorts()
  f.answerHttp((req) => {
    const path = new URL(req.path, 'http://x').searchParams.get('path') ?? ''
    return { status: 200, body: { path, entries: FOLDERS[path] ?? [], truncated: false, warning: null } }
  })
  const tree = openFolderTree(f.ports)
  tree.start()
  return tree
}

function view(tree: Tree, selected: string | null, visible: boolean) {
  return (
    <div className="seal-app seal seal-light app" style={{ height: '100vh' }}>
      <main className="main files" style={{ height: 600 }}><div className="files-body"><div className="steps is-list">
        <FolderTree tree={tree} showHidden={false} selected={selected} visible={visible} onOpen={() => undefined} />
      </div></div></main>
    </div>
  )
}

afterEach(cleanup)

const nav = () => document.querySelector<HTMLElement>('nav.files-tree')!
const row = (path: string) => document.querySelector<HTMLElement>(`a.files-tree-row[title="${path}"]`)!
function inView(el: HTMLElement): boolean {
  const box = nav().getBoundingClientRect()
  const r = el.getBoundingClientRect()
  return r.top >= box.top && r.bottom <= box.bottom
}

it('the folder the page opened on is scrolled into view once; after that the tree stays where it is', async () => {
  await page.viewport(1280, 800)
  const tree = setup()
  const { rerender } = render(view(tree, '/d150/inner', true))
  tree.reveal('/d150/inner')
  await flush()
  expect(nav().scrollTop).toBeGreaterThan(0)
  expect(inView(row('/d150/inner'))).toBe(true)
  // Going elsewhere moves the mark only: no scrolling, nothing opened.
  nav().scrollTop = 0
  rerender(view(tree, '/d199', true))
  await flush()
  expect(nav().scrollTop).toBe(0)
  expect(tree.get().expanded).toEqual(['/d150', '/d150/inner'])
})

it('on a narrow window the tree is scrolled to it when it is first shown', async () => {
  await page.viewport(1280, 800)
  const tree = setup()
  const { rerender } = render(view(tree, '/d150/inner', false))
  tree.reveal('/d150/inner')
  await flush()
  expect(tree.get().revealing).toBe('/d150/inner')
  rerender(view(tree, '/d150/inner', true))
  await flush()
  expect(inView(row('/d150/inner'))).toBe(true)
  expect(tree.get().revealing).toBeNull()
})
