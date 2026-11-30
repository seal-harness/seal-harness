/**
 * A reply's text, formatted. Blocks are stacked with the design's 8 px gap,
 * the same spacing the message row uses between its parts.
 */

import { parseMarkdownCached } from '../../core/markdown/parse'
import { drawBlock } from './MarkdownBlock'

export function Markdown({ text }: { text: string }) {
  return <div className="col">{parseMarkdownCached(text).map(drawBlock)}</div>
}
