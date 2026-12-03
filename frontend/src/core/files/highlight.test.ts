import { HIGHLIGHT_THEME, inBlocks, readTokens, safeColor, splitLines, toSpans } from './highlight'

describe('safeColor', () => {
  it.each(['var(--hl-token-keyword)', 'var(--hl-foreground)'])('keeps %s', (c) => {
    expect(safeColor(c)).toBe(c)
  })

  it.each([
    '#ff0000', 'red', 'var(--text)', 'var(--hl-x) ', 'var(--hl-x);background:red', 'var(--hl-x, red)',
    'var(--hl-X)', 'url(x)', '', undefined, 3, null,
  ])('drops %j', (c) => {
    expect(safeColor(c)).toBeNull()
  })

  it('accepts every colour the theme can give', () => {
    const colours = [
      ...Object.values(HIGHLIGHT_THEME.colors),
      ...HIGHLIGHT_THEME.tokenColors.map((t) => t.settings.foreground).filter((c) => c !== undefined),
    ]
    expect(colours.length).toBeGreaterThan(5)
    for (const c of colours) expect(safeColor(c)).toBe(c)
  })
})

describe('toSpans', () => {
  it('gives each token its colour and style, plain where it has the default colour', () => {
    expect(toSpans([
      { content: 'const', color: 'var(--hl-token-keyword)' },
      { content: ' x ', color: 'var(--hl-foreground)' },
      { content: '# Title', color: 'var(--hl-token-keyword)', fontStyle: 2 },
      { content: 'link', fontStyle: 1 | 4 },
    ])).toEqual([
      { text: 'const', color: 'var(--hl-token-keyword)', className: '' },
      { text: ' x ', color: null, className: '' },
      { text: '# Title', color: 'var(--hl-token-keyword)', className: 'hl-b' },
      { text: 'link', color: null, className: 'hl-i hl-u' },
    ])
  })

  it('joins neighbours that look the same', () => {
    expect(toSpans([
      { content: 'a', color: 'var(--hl-token-string)' },
      { content: 'b', color: 'var(--hl-token-string)' },
      { content: 'c' },
      { content: 'd', color: 'var(--hl-foreground)' },
    ])).toEqual([
      { text: 'ab', color: 'var(--hl-token-string)', className: '' },
      { text: 'cd', color: null, className: '' },
    ])
  })

  it('drops a colour that is not one of ours, keeping the text', () => {
    expect(toSpans([{ content: '<b>x</b>', color: 'red;background:url(x)' }])).toEqual([{ text: '<b>x</b>', color: null, className: '' }])
  })

  it('gives nothing for an empty line', () => {
    expect(toSpans([])).toEqual([])
  })
})

describe('readTokens', () => {
  const lines = ['let a', '', 'b']

  it('takes tokens whose text is exactly the lines', () => {
    const tokens = [[{ content: 'let', color: 'var(--hl-token-keyword)' }, { content: ' a' }], [], [{ content: 'b', fontStyle: 0 }]]
    expect(readTokens(tokens, lines)).toEqual(tokens)
  })

  it.each([
    ['too few lines', [[{ content: 'let a' }], []]],
    ['different text', [[{ content: 'let b' }], [], [{ content: 'b' }]]],
    ['not a list', { lines: [] }],
    ['a line that is not a list', ['let a', [], []]],
    ['a token with no text', [[{ color: 'x' }], [], [{ content: 'b' }]]],
    ['a colour that is not text', [[{ content: 'let a', color: 1 }], [], [{ content: 'b' }]]],
    ['a style that is not a number', [[{ content: 'let a', fontStyle: 'bold' }], [], [{ content: 'b' }]]],
    ['nothing', null],
  ])('refuses %s', (_why, tokens) => {
    expect(readTokens(tokens, lines)).toBeNull()
  })
})

describe('splitLines and inBlocks', () => {
  it('splits on LF and CRLF, keeping a last empty line', () => {
    expect(splitLines('a\r\nb\nc\n')).toEqual(['a', 'b', 'c', ''])
    expect(splitLines('')).toEqual([''])
  })

  it('cuts a list into blocks of the given size', () => {
    expect(inBlocks([1, 2, 3, 4, 5], 2)).toEqual([[1, 2], [3, 4], [5]])
    expect(inBlocks([1], 2)).toEqual([[1]])
  })
})
