import { createFakePorts } from '../connection/fakePorts'
import { createAppearance, readChoice, themeFor } from './theme'

it('follows the system until light or dark is chosen', () => {
  expect(themeFor('system', true)).toBe('dark')
  expect(themeFor('system', false)).toBe('light')
  expect(themeFor('light', true)).toBe('light')
  expect(themeFor('dark', false)).toBe('dark')
})

it('reads anything but light or dark as the system', () => {
  expect(readChoice(null)).toBe('system')
  expect(readChoice('blue')).toBe('system')
  expect(readChoice('dark')).toBe('dark')
})

it('keeps the choice for the next page of this browser', () => {
  const { ports } = createFakePorts()
  const first = createAppearance(ports.sharedStore)
  expect(first.get()).toEqual({ choice: 'system', kept: true })
  first.choose('dark')
  expect(first.get()).toEqual({ choice: 'dark', kept: true })
  expect(createAppearance(ports.sharedStore).get().choice).toBe('dark')
  first.choose('system')
  expect(createAppearance(ports.sharedStore).get().choice).toBe('system')
})

it('takes a choice made in another tab at once', () => {
  const fake = createFakePorts()
  const appearance = createAppearance(fake.ports.sharedStore)
  const told = vi.fn()
  appearance.subscribe(told)
  fake.changeElsewhere('seal.theme', 'light')
  expect(appearance.get().choice).toBe('light')
  expect(told).toHaveBeenCalledTimes(1)
  fake.changeElsewhere('seal.other', 'x')
  expect(told).toHaveBeenCalledTimes(1)
  fake.changeElsewhere(null, null)
  expect(appearance.get().choice).toBe('system')
})

it('still applies a choice the browser refuses to keep, and says so', () => {
  const { ports } = createFakePorts()
  ports.sharedStore.set = () => { throw new Error('quota') }
  const appearance = createAppearance(ports.sharedStore)
  appearance.choose('dark')
  expect(appearance.get()).toEqual({ choice: 'dark', kept: false })
})
