import { useEffect, useRef } from 'react'
import { revealRow, treeNodes, type FolderTree as Tree, type TreeNode } from '../../core/files/tree'
import { useStore } from '../bind/core'
import { appLink } from '../kit/AppLink'
import { ChevronRight } from '../kit/icons'
import { FolderIcon } from './icons'

const NOTE = { margin: 0, padding: '4px 12px' } as const
const indent = (depth: number) => ({ paddingLeft: 8 + depth * 14 })

function Node({ node, depth, tree, onOpen }: { node: TreeNode; depth: number; tree: Tree; onOpen: (path: string) => void }) {
  // A folder known to hold no folders has no arrow; its place is kept so the names line up.
  const chevron = (
    <span className="faint files-tree-chevron" style={{ transform: node.expanded ? 'rotate(90deg)' : undefined, visibility: node.leaf ? 'hidden' : undefined }}>
      <ChevronRight />
    </span>
  )
  return (
    <li>
      <a className={`files-tree-row${node.selected ? ' is-active' : ''}`} style={indent(depth)}
        aria-expanded={node.leaf ? undefined : node.expanded} aria-current={node.selected ? 'true' : undefined}
        title={node.path}
        {...appLink({ page: 'files', path: node.path }, () => { if (!node.leaf) tree.toggle(node.path); onOpen(node.path) })}>
        {chevron}<span className="faint" style={{ display: 'flex' }}><FolderIcon /></span><span className="clip">{node.name}</span>
      </a>
      {node.expanded && node.status === 'loading' ? <p className="t-meta" style={{ ...NOTE, ...indent(depth + 2) }}>Loading…</p> : null}
      {node.expanded && node.status === 'failed' ? (
        <p className="t-meta row" style={{ ...NOTE, ...indent(depth + 2), gap: 8 }}>
          Couldn't list it.<button type="button" className="btn btn-sm" onClick={() => tree.retry(node.path)}>Try again</button>
        </p>
      ) : null}
      {node.children && node.children.length > 0 ? (
        <ul className="files-tree-list">{node.children.map((c) => <Node key={c.path} node={c} depth={depth + 1} tree={tree} onOpen={onOpen} />)}</ul>
      ) : null}
    </li>
  )
}

/**
 * The folder tree from `/`, folders only: they open and close in place, and
 * every row leads to its place. The row a reveal ends on is scrolled into
 * view once, when the tree is `visible`.
 */
export function FolderTree({ tree, showHidden, selected, visible = true, onOpen, onClose }: {
  tree: Tree
  showHidden: boolean
  selected: string | null
  visible?: boolean
  onOpen: (path: string) => void
  /** On a narrow window: back to the folder list. */
  onClose?: () => void
}) {
  const state = useStore(tree)
  const nav = useRef<HTMLElement>(null)
  useEffect(() => {
    if (!visible || state.revealing === null) return
    const row = revealRow(state)
    if (row === undefined) return
    const el = row === null ? undefined : [...nav.current?.querySelectorAll<HTMLElement>('a.files-tree-row') ?? []].find((a) => a.title === row)
    el?.scrollIntoView?.({ block: 'center' })
    tree.revealDone()
  }, [state, visible, tree])
  const nodes = treeNodes(state, { showHidden, selected })
  const rootFailed = state.failed.includes('/')
  return (
    <nav ref={nav} className="list files-tree" aria-label="Folder tree">
      <div className="list-head">
        <h2 className="t-head">Folders</h2>
        {onClose ? <button type="button" className="btn btn-sm push" onClick={onClose}>Back to the list</button> : null}
      </div>
      {rootFailed ? (
        <p className="t-meta row" style={{ ...NOTE, gap: 8, padding: '12px 16px' }} role="alert">
          Couldn't list /.<button type="button" className="btn btn-sm" onClick={() => tree.retry('/')}>Try again</button>
        </p>
      ) : !state.listings['/'] ? <p className="t-meta" role="status" style={{ ...NOTE, padding: '12px 16px' }}>Loading…</p>
        : <ul className="files-tree-list" style={{ padding: '4px 0' }}>{nodes.map((n) => <Node key={n.path} node={n} depth={0} tree={tree} onOpen={onOpen} />)}</ul>}
    </nav>
  )
}
