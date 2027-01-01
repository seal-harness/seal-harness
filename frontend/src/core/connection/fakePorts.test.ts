import { createFakePorts } from './fakePorts'

it('counts the timers left armed, so a test can prove one was cancelled', () => {
  const fake = createFakePorts()
  expect(fake.pendingTimers()).toBe(0)
  const stop = fake.ports.clock.setTimer(1000, () => {})
  expect(fake.pendingTimers()).toBe(1)
  stop()
  expect(fake.pendingTimers()).toBe(0)
})

it('says what each store holds, so a test can prove nothing was written', () => {
  const fake = createFakePorts()
  expect(fake.tabEntries()).toEqual([])
  expect(fake.sharedEntries()).toEqual([])
  fake.ports.tabStore.set('a', '1')
  fake.ports.sharedStore.set('b', '2')
  expect(fake.tabEntries()).toEqual([['a', '1']])
  expect(fake.sharedEntries()).toEqual([['b', '2']])
})
