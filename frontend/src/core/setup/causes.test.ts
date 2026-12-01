import { causeSentence } from './causes'

it('words a cause from its code only; an unknown code gets a fixed sentence, not its own text', () => {
  expect(causeSentence('provider-rate-limited')).toBe('The provider refused the request: too many requests')
  expect(causeSentence('interrupted')).toBe('The turn was cut off when Seal stopped')
  expect(causeSentence('reply-broke-off')).toBe('The reply broke off')
  expect(causeSentence('other:SomeException leaked text')).toBe('A failure this app does not recognise')
})
