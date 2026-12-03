import { causeSentence, knownCause } from './causes'

it('words a cause from its code only; an unknown code gets a fixed sentence, not its own text', () => {
  expect(causeSentence('provider-rate-limited')).toBe('The provider refused the request: too many requests')
  expect(causeSentence('interrupted')).toBe('The turn was cut off when Seal stopped')
  expect(causeSentence('reply-broke-off')).toBe('The reply broke off')
  expect(causeSentence('other:SomeException leaked text')).toBe('A failure this app does not recognise')
})

it('words every cause a turn failure can have, models without image support among them', () => {
  expect(causeSentence('images-not-supported')).toBe('The model does not accept images')
  expect(knownCause('images-not-supported')).toBe(true)
})
