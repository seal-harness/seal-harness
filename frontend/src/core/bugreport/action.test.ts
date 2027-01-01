import { createActionRecord } from './action'

it('starts with no last action', () => {
  expect(createActionRecord().get()).toEqual({ last: null })
})

it('records which action was taken last', () => {
  const a = createActionRecord()
  a.set('record')
  expect(a.get().last).toBe('record')
  a.set('screenshot')
  expect(a.get().last).toBe('screenshot')
})

it('tells subscribers when the last action changes, and not when it is set to the same one', () => {
  const a = createActionRecord()
  let calls = 0
  a.subscribe(() => { calls++ })
  a.set('record')
  a.set('record')
  expect(calls).toBe(1)
  a.set('screenshot')
  expect(calls).toBe(2)
})
