import type { Machine, MachineList } from '../api/machines'
import { chosenMachine, machinePicker } from './picker'

const m = (name: string, selectable = true): Machine => ({
  name, host: null, user: null, port: null, workspace: null, isDefault: false, isLocal: name === 'local', selectable, reason: selectable ? null : 'host is required', summary: null,
})
const list = (ms: Machine[], defaultName: string | null = null): MachineList => ({ machines: ms, defaultName })

it('is hidden with one usable machine or none, and lists only usable ones', () => {
  expect(machinePicker(undefined)).toEqual({ names: [], defaultName: null, shown: false })
  expect(machinePicker(list([m('local')])).shown).toBe(false)
  expect(machinePicker(list([m('local'), m('broken', false)])).shown).toBe(false)
  expect(machinePicker(list([m('local'), m('builder'), m('broken', false)], 'builder'))).toEqual({ names: ['local', 'builder'], defaultName: 'builder', shown: true })
})

it('sends a chosen machine only while it can still be chosen', () => {
  const p = machinePicker(list([m('local'), m('builder')]))
  expect(chosenMachine(p, 'builder')).toBe('builder')
  expect(chosenMachine(p, null)).toBeNull()
  expect(chosenMachine(p, 'gone')).toBeNull()
})

it('names and sends the only usable machine when the picker is hidden', () => {
  // With allow_localhost = false and one remote machine, the picker has no
  // choice to offer. Sending nothing left the session with no machine
  // (NoMachineSelected), so the sole machine has to be used.
  const p = machinePicker(list([m('builder')]))
  expect(p.shown).toBe(false)
  expect(p.defaultName).toBe('builder')
  expect(chosenMachine(p, null)).toBe('builder')
  expect(chosenMachine(machinePicker(list([])), null)).toBeNull()
  expect(chosenMachine(machinePicker(list([m('local')])), null)).toBe('local')
})

it('names local as the default when none is stored and local can be used', () => {
  expect(machinePicker(list([m('local'), m('builder')])).defaultName).toBe('local')
  expect(machinePicker(list([m('local', false), m('builder'), m('b2')])).defaultName).toBeNull()
  expect(machinePicker(list([m('local'), m('builder')], 'builder')).defaultName).toBe('builder')
})
