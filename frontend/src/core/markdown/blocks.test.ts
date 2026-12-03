import { createBlockSplitter, type MdChunk } from './blocks'
import { parseMarkdown } from './parse'

const SAMPLE = [
  '# Cache the model list',
  '',
  'Failures are **not** cached.  ',
  'A recovered endpoint reads as working.',
  '',
  '- first case',
  '',
  '- second case',
  '  - nested',
  '',
  '12 cases in all, then:',
  '',
  '1. write tests',
  '2. make them pass',
  '',
  '> quoted',
  '',
  '> still the same quote',
  '',
  '```sh',
  'make test',
  '',
  '- not a list',
  '```',
  '',
  '| case | result |',
  '|:-----|-------:|',
  '| one  | pass   |',
  '',
  '---',
  '',
  'Done with `make check`.',
].join('\n')

const blocksOf = (chunks: readonly MdChunk[]) => chunks.flatMap((c) => c.blocks)

it('keeps every finished block as the same object while text streams in', () => {
  const splitter = createBlockSplitter()
  let previous: readonly MdChunk[] = []
  for (let n = 1; n <= SAMPLE.length; n++) {
    const prefix = SAMPLE.slice(0, n)
    const chunks = splitter.split(prefix)
    for (let i = 0; i < previous.length - 1; i++) {
      expect(chunks[i], `block ${i} after ${n} characters`).toBe(previous[i])
    }
    expect(blocksOf(chunks)).toEqual(parseMarkdown(prefix))
    previous = chunks
  }
  expect(new Set(previous.map((c) => c.id)).size).toBe(previous.length)
  expect(previous.length).toBe(10)
})

it('returns the same list when the text has not changed', () => {
  const splitter = createBlockSplitter()
  const first = splitter.split('one\n\ntwo')
  expect(splitter.split('one\n\ntwo')).toBe(first)
})

it('keeps unchanged blocks when the text is replaced rather than extended', () => {
  const splitter = createBlockSplitter()
  const [one] = splitter.split('one\n\ntwo')
  const next = splitter.split('one\n\nthree')
  expect(next[0]).toBe(one)
  expect(blocksOf(next)).toEqual(parseMarkdown('one\n\nthree'))
})
