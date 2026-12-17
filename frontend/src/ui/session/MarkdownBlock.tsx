/**
 * Draws parsed Markdown as React elements with the design's classes. Every
 * node is an element built from our own parser's tree, so text from a reply
 * can never become HTML: raw tags arrive here as text, images arrive as
 * links, and links have already passed the parser's target check; they
 * pass it again here against this page's own origin.
 *
 * Where links are inert (a file's text, not a reply), a link is drawn as its
 * words followed by its target, and nothing is clickable.
 */

import { createContext, useContext, type CSSProperties, type ReactNode } from 'react'
import { filesPageHref } from '../../core/markdown/fileLink'
import { sanitizeHref, type MdAlign, type MdBlock, type MdInline } from '../../core/markdown/parse'

export type MdLinks = 'live' | 'inert'
export const MarkdownLinks = createContext<MdLinks>('live')

function Link({ href, children }: { href: string; children: ReactNode }) {
  const links = useContext(MarkdownLinks)
  const safe = links === 'live' ? sanitizeHref(href, window.location.origin) : null
  // A bare host path opens on the Files page; any other link is drawn as written.
  const target = safe === null ? null : (filesPageHref(safe) ?? safe)
  if (target !== null) {
    return <a href={target} target="_blank" rel="noopener noreferrer nofollow">{children}</a>
  }
  return <span title={href}>{children} <span className="t-meta">({href})</span></span>
}

const LIST: CSSProperties = { paddingLeft: 20 }
const HEADING: CSSProperties = { margin: 0 }
const CODE_BLOCK: CSSProperties = { margin: 0, overflowX: 'auto', whiteSpace: 'pre' }
const QUOTE: CSSProperties = { margin: 0, paddingLeft: 12, borderLeft: '4px solid var(--line)', color: 'var(--muted)' }
const RULE: CSSProperties = { margin: 0, border: 0, borderTop: '1px solid var(--line)' }
const TABLE_WRAP: CSSProperties = { overflowX: 'auto' }
const TABLE: CSSProperties = { borderCollapse: 'collapse' }

function cellStyle(align: MdAlign | undefined): CSSProperties {
  return { border: '1px solid var(--line)', padding: '4px 8px', textAlign: align ?? 'left' }
}

function inlines(nodes: MdInline[]): ReactNode[] {
  return nodes.map(inline)
}

function inline(node: MdInline, key: number): ReactNode {
  switch (node.kind) {
    case 'text':
      return node.text
    case 'break':
      return <br key={key} />
    case 'code':
      return <code key={key} className="code">{node.code}</code>
    case 'bold':
      return <strong key={key} className="strong">{inlines(node.inline)}</strong>
    case 'italic':
      return <em key={key}>{inlines(node.inline)}</em>
    case 'strike':
      return <del key={key}>{inlines(node.inline)}</del>
    case 'link':
      return <Link key={key} href={node.href}>{inlines(node.inline)}</Link>
  }
}

function list(block: Extract<MdBlock, { kind: 'list' }>, key: number): ReactNode {
  const items = block.items.map((item, i) => (
    <li key={i}>
      {inlines(item.inline)}
      {item.blocks.map(drawBlock)}
    </li>
  ))
  if (!block.ordered) return <ul key={key} className="msg-body" style={LIST}>{items}</ul>
  const start = block.start === 1 ? undefined : block.start
  return <ol key={key} className="msg-body" style={LIST} start={start}>{items}</ol>
}

function table(block: Extract<MdBlock, { kind: 'table' }>, key: number): ReactNode {
  return (
    <div key={key} style={TABLE_WRAP}>
      <table style={TABLE}>
        <thead>
          <tr>
            {block.header.map((cell, c) => (
              <th key={c} className="strong" style={cellStyle(block.align[c])}>{inlines(cell)}</th>
            ))}
          </tr>
        </thead>
        <tbody>
          {block.rows.map((row, r) => (
            <tr key={r}>
              {row.map((cell, c) => (
                <td key={c} style={cellStyle(block.align[c])}>{inlines(cell)}</td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  )
}

/** Headings inside a reply sit below the page's own: `#` becomes h3. */
const HEADING_TAGS = ['h3', 'h4', 'h5', 'h6', 'h6', 'h6'] as const

export function drawBlock(block: MdBlock, key: number): ReactNode {
  switch (block.kind) {
    case 'heading': {
      const Tag = HEADING_TAGS[block.level - 1] ?? 'h6'
      return <Tag key={key} className="t-head" style={HEADING}>{inlines(block.inline)}</Tag>
    }
    case 'code':
      return <pre key={key} className="codeblock" style={CODE_BLOCK}>{block.code}</pre>
    case 'para':
      return <p key={key} className="msg-body">{inlines(block.inline)}</p>
    case 'list':
      return list(block, key)
    case 'quote':
      return <blockquote key={key} className="col" style={QUOTE}>{block.blocks.map(drawBlock)}</blockquote>
    case 'hr':
      return <hr key={key} style={RULE} />
    case 'table':
      return table(block, key)
  }
}
