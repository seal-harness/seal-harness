import { compactCount, contextText, elapsedText, modelCommand, sessionModelKey } from './model'

it('changes a session model with the /model command, only for names that are one plain word', () => {
  expect(modelCommand('ollama', 'llama3.2:3b')).toBe('/model use ollama llama3.2:3b')
  expect(modelCommand('ollama', 'two words')).toBeNull()
  expect(modelCommand('ollama', '--help')).toBeNull()
  expect(modelCommand('', 'm')).toBeNull()
  expect(modelCommand('openai', '')).toBeNull()
})

it('names a session model by provider and model', () => {
  expect(sessionModelKey('ollama', 'llama3.2')).toBe('ollama/llama3.2')
})

it('counts like the old status bar: 30, 8.2k, 128k', () => {
  expect(compactCount(30)).toBe('30')
  expect(compactCount(8192)).toBe('8.2k')
  expect(compactCount(128000)).toBe('128k')
  expect(compactCount(1000)).toBe('1k')
  expect(compactCount(1_000_000)).toBe('1M')
  expect(compactCount(132_005_500)).toBe('132M')
  expect(compactCount(529_323_900)).toBe('529.3M')
  expect(compactCount(999_960)).toBe('1M')
  expect(compactCount(2_500_000_000)).toBe('2.5B')
})

it('says how full the context window is', () => {
  expect(contextText(30, 8192)).toBe('30 / 8.2k (0%)')
  expect(contextText(4096, 8192)).toBe('4.1k / 8.2k (50%)')
  expect(contextText(9000, 8192)).toBe('9k / 8.2k (110%)')
  expect(contextText(383_000, 1_000_000)).toBe('383k / 1M (38%)')
  expect(contextText(30, 0)).toBe('30 used')
})

it('shows how long a session has existed', () => {
  expect(elapsedText(0)).toBe('00:00')
  expect(elapsedText(65_000)).toBe('01:05')
  expect(elapsedText(3_725_000)).toBe('01:02:05')
  expect(elapsedText(-5)).toBe('00:00')
  expect(elapsedText(Number.NaN)).toBe('')
})
