import { treeNodes, type FolderTree as Tree, type TreeNode } from '../../core/files/tree'
import { useStore } from '../bind/core'
import { appLink } from '../kit/AppLink'
import { ChevronRight } from '../kit/icons'
import { FileIcon, FolderIcon, LinkIcon } from './icons'

const NOTE = { margin: 0, padding: '4px 12px' } as const
const indent = (depth: number) => ({ paddingLeft: 8 + depth * 14 })

function Node({ node, depth, tree, onOpen }: { node: TreeNode; depth: number; tree: Tree; onOpen: (path: string) => void }) {
  const icon = node.kind === 'folder' ? <FolderIcon /> : node.kind === 'link' ? <LinkIcon /> : <FileIcon />
  const chevron = (
    <span className="faint files-tree-chevron" style={{ transform: node.expanded ? 'rotate(90deg)' : undefined, visibility: node.kind === 'folder' ? undefined : 'hidden' }}>
      <ChevronRight />
    </span>
  )
  const body = <>{chevron}<span className="faint" style={{ display: 'flex' }}>{icon}</span><span className="clip">{node.name}</span></>
  return (
    <li>
      {node.kind === 'link' ? (
        // A link could lead anywhere, so it is listed but never opened.
        <div className="files-tree-row" style={indent(depth)} title="Links aren't followed, so they can't be opened here.">{body}</div>
      ) : (
        <a className={`files-tree-row${node.selected ? ' is-active' : ''}`} style={indent(depth)}
          aria-expanded={node.kind === 'folder' ? node.expanded : undefined} aria-current={node.selected ? 'true' : undefined}
          title={node.path}
          {...appLink({ page: 'files', path: node.path }, () => { if (node.kind === 'folder') tree.toggle(node.path); onOpen(node.path) })}>
          {body}
        </a>
      )}
      {node.expanded && node.status === 'loading' ? <p className="t-meta" style={{ ...NOTE, ...indent(depth + 2) }}>Loading…</p> : null}
      {node.expanded && node.status === 'failed' ? (
        <p className="t-meta row" style={{ ...NOTE, ...indent(depth + 2), gap: 8 }}>
          Couldn't list it.<button type="button" className="btn btn-sm" onClick={() => tree.retry(node.path)}>Try again</button>
        </p>
      ) : null}
      {node.children && node.children.length === 0 ? <p className="t-meta" style={{ ...NOTE, ...indent(depth + 2) }}>empty</p> : null}
      {node.children && node.children.length > 0 ? (
        <ul className="files-tree-list">{node.children.map((c) => <Node key={c.path} node={c} depth={depth + 1} tree={tree} onOpen={onOpen} />)}</ul>
      ) : null}
    </li>
  )
}

/** The folder tree from `/`: folders open and close in place, and every row leads to its place. */
export function FolderTree({ tree, showHidden, selected, onOpen, onClose }: {
  tree: Tree
  showHidden: boolean
  selected: string | null
  onOpen: (path: string) => void
  /** On a narrow window: back to the folder list. */
  onClose?: () => void
}) {
  const state = useStore(tree)
  const nodes = treeNodes(state, { showHidden, selected })
  const rootFailed = state.failed.includes('/')
  return (
    <nav className="list files-tree" aria-label="Folder tree">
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
