import { onSignedOut, reportSignedOut } from './signedOut'

it('tells each listener until it stops listening', () => {
  const heard: string[] = []
  const stopA = onSignedOut(() => heard.push('a'))
  const stopB = onSignedOut(() => heard.push('b'))
  reportSignedOut()
  stopA()
  reportSignedOut()
  stopB()
  reportSignedOut()
  expect(heard).toEqual(['a', 'b', 'b'])
})
