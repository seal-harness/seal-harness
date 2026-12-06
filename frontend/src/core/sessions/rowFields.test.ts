import { createFakePorts } from '../connection/fakePorts'
import type { SessionInfo } from '../wire/session'
import { createRowFields, DEFAULT_ROW_FIELDS, moveField, parseRowFields, rowParts, toggleField } from './rowFields'

const s: SessionInfo = {
  id: 's1', agent: 'reviewer', model: 'claude-sonnet-4-20250514', runtime: 'session:anthropic', channel: 'telegram', channelUserId: '42',
  repoUrl: 'git@github.com:acme/widgets.git', description: 'x', autoSummary: null, firstMessageSnippet: null,
  createdAt: '2026-11-30T10:00:00Z', lastActive: '2026-11-30T10:00:00Z', tokensUsed: null, tokensTotal: null,
  lastEntryId: null, lastEntryAt: null, mark: 'active', machine: 'gpu-box',
}

it('reads a remembered choice, and falls back to the default for anything broken', () => {
  expect(parseRowFields(null)).toEqual(DEFAULT_ROW_FIELDS)
  expect(parseRowFields('["model","agent"]')).toEqual(['model', 'agent'])
  expect(parseRowFields('["model","nonsense"]')).toEqual(['model'])
  expect(parseRowFields('not json')).toEqual(DEFAULT_ROW_FIELDS)
  expect(parseRowFields('{}')).toEqual(DEFAULT_ROW_FIELDS)
  expect(parseRowFields('[]')).toEqual(DEFAULT_ROW_FIELDS)
  expect(parseRowFields('["model","model"]')).toEqual(DEFAULT_ROW_FIELDS)
})

it('turns fields on at the end and off, but never the last one', () => {
  expect(toggleField(['repo'], 'model')).toEqual(['repo', 'model'])
  expect(toggleField(['repo', 'model'], 'repo')).toEqual(['model'])
  expect(toggleField(['repo'], 'repo')).toEqual(['repo'])
})

it('moves a field up or down, and not past either end', () => {
  expect(moveField(['a', 'b', 'c'] as never, 'b' as never, -1)).toEqual(['b', 'a', 'c'])
  expect(moveField(['a', 'b', 'c'] as never, 'b' as never, 1)).toEqual(['a', 'c', 'b'])
  expect(moveField(['a', 'b'] as never, 'a' as never, -1)).toEqual(['a', 'b'])
  expect(moveField(['a', 'b'] as never, 'b' as never, 1)).toEqual(['a', 'b'])
})

it('the second line shows the chosen fields in order, leaving out the ones a session has nothing for', () => {
  expect(rowParts(s, ['provider', 'model', 'agent', 'repo', 'channel', 'machine']).map((p) => p.text))
    .toEqual(['anthropic', 'sonnet-4', 'reviewer', 'widgets', 'Telegram: 42', 'on gpu-box'])
  expect(rowParts(s, ['repo'])[0]).toEqual({ field: 'repo', text: 'widgets', title: 'git@github.com:acme/widgets.git' })
  const plain = { ...s, agent: null, repoUrl: null, channel: null, machine: 'local', runtime: '' }
  expect(rowParts(plain, ['agent', 'repo', 'machine', 'provider', 'channel']).map((p) => p.text)).toEqual(['Web'])
})

it('remembers the choice in this browser', () => {
  const fake = createFakePorts()
  const a = createRowFields(fake.ports.sharedStore)
  expect(a.get()).toEqual(DEFAULT_ROW_FIELDS)
  a.set(['model', 'repo'])
  expect(a.get()).toEqual(['model', 'repo'])
  expect(createRowFields(fake.ports.sharedStore).get()).toEqual(['model', 'repo'])
})
