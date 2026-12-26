import { IMAGE_PREVIEW_LIMIT, previewKind, prettyJson } from './preview'

it('names the gateway draws as pictures preview as images, whatever their case', () => {
  for (const n of ['a.png', 'b.JPG', 'c.jpeg', 'd.gif', 'e.webp', 'f.avif', 'g.bmp', 'h.ico', 'i.svg']) expect(previewKind(n)).toBe('image')
})

it('a hidden file named like an image is not one, as the gateway says', () => {
  expect(previewKind('.png')).toBe('text')
})

it('Markdown and JSON are recognised by their names; everything else is text', () => {
  expect(previewKind('README.md')).toBe('markdown')
  expect(previewKind('notes.Markdown')).toBe('markdown')
  expect(previewKind('package.json')).toBe('json')
  expect(previewKind('page.html')).toBe('text')
  expect(previewKind('Makefile')).toBe('text')
  expect(previewKind('archive.png.gz')).toBe('text')
})

it('JSON that parses is shown indented', () => {
  expect(prettyJson('{"a":[1,2],"b":{"c":null}}', false)).toEqual({ text: '{\n  "a": [\n    1,\n    2\n  ],\n  "b": {\n    "c": null\n  }\n}', note: null })
})

it('a number too long for JavaScript keeps its digits, and empty objects stay on one line', () => {
  expect(prettyJson('[12345678901234567890123, {}, [ ], "a \\" , {"]', false).text).toBe('[\n  12345678901234567890123,\n  {},\n  [],\n  "a \\" , {"\n]')
})

it('JSON is shown as written when it is cut short or does not parse', () => {
  expect(prettyJson('{"a":1}', true)).toEqual({ text: '{"a":1}', note: 'cut-short' })
  expect(prettyJson('{"a":', false)).toEqual({ text: '{"a":', note: 'invalid' })
})

it('images over 32 MiB are too large to preview', () => {
  expect(IMAGE_PREVIEW_LIMIT).toBe(32 * 1024 * 1024)
})
