import type { MachineList } from '../api/machines'

/**
 * The machine picker of the new-session page: the machines a session can
 * run on, and the default. Shown only when there is a choice, that is more
 * than one usable machine.
 */
export type MachinePicker = { names: string[]; defaultName: string | null; shown: boolean }

export function machinePicker(l: MachineList | undefined): MachinePicker {
  const names = (l?.machines ?? []).filter((m) => m.selectable).map((m) => m.name)
  return { names, defaultName: l?.defaultName ?? null, shown: names.length > 1 }
}

/** The machine to send: the one chosen while it can still be chosen, else none, so Seal's default decides. */
export function chosenMachine(p: MachinePicker, chosen: string | null): string | null {
  return p.shown && chosen !== null && p.names.includes(chosen) ? chosen : null
}
