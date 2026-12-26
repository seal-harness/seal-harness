/**
 * A reply's text, formatted. Blocks are stacked with the design's 8 px gap,
 * the same spacing the message row uses between its parts.
 *
 * While a reply streams in, the splitter hands back finished chunks as the
 * same objects, so the memoised chunk below skips them and only the last
 * one draws again.
 */

import { memo, useMemo, useState } from 'react'
import { createBlockSplitter, type MdChunk } from '../../core/markdown/blocks'
import { drawBlock, MarkdownLinks, type MdLinks } from './MarkdownBlock'

const Chunk = memo(function Chunk({ chunk }: { chunk: MdChunk }) {
  return <>{chunk.blocks.map(drawBlock)}</>
})

/** `links="inert"` shows links as text with their target: for text from a file rather than a reply. */
export function Markdown({ text, streaming = false, links = 'live' }: { text: string; streaming?: boolean; links?: MdLinks }) {
  const [splitter] = useState(createBlockSplitter)
  const chunks = useMemo(() => splitter.split(text), [splitter, text])
  return (
    <MarkdownLinks.Provider value={links}>
      <div className="col" aria-busy={streaming || undefined}>
        {chunks.map((chunk) => <Chunk key={chunk.id} chunk={chunk} />)}
      </div>
    </MarkdownLinks.Provider>
  )
}
