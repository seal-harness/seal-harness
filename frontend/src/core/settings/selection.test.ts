import { createFakePorts } from '../connection/fakePorts'
import { createSelection, shown } from './selection'

it('the chosen item is kept in this tab per area and opening writes nothing', () => {
  const { ports } = createFakePorts()
  const writes: string[] = []
  const set = ports.tabStore.set
  ports.tabStore.set = (k, v) => { writes.push(k); set(k, v) }
  const first = createSelection(ports.tabStore, 'skills')
  expect(first.get()).toEqual({ kind: 'none' })
  expect(writes).toEqual([])
  first.choose({ kind: 'item', id: 'core/style' })
  expect(createSelection(ports.tabStore, 'skills').get()).toEqual({ kind: 'item', id: 'core/style' })
  expect(createSelection(ports.tabStore, 'agents').get()).toEqual({ kind: 'none' })
})

it('shows the chosen item while it exists, otherwise the first one', () => {
  expect(shown({ kind: 'item', id: 'b' }, ['a', 'b'])).toEqual({ kind: 'item', id: 'b' })
  expect(shown({ kind: 'item', id: 'gone' }, ['a', 'b'])).toEqual({ kind: 'item', id: 'a' })
  expect(shown({ kind: 'none' }, [])).toEqual({ kind: 'none' })
  expect(shown({ kind: 'new' }, ['a'])).toEqual({ kind: 'new' })
})
