import type { MachineList } from '../api/machines'

/**
 * The machine picker of the new-session page: the machines a session can
 * run on, and the default. Shown only when there is a choice, that is more
 * than one usable machine.
 */
export type MachinePicker = { names: string[]; defaultName: string | null; shown: boolean }

export function machinePicker(l: MachineList | undefined): MachinePicker {
  const usable = (l?.machines ?? []).filter((m) => m.selectable)
  const names = usable.map((m) => m.name)
  // With no default stored, Seal starts new sessions on local, when it may.
  const defaultName = l?.defaultName ?? usable.find((m) => m.isLocal)?.name ?? null
  return { names, defaultName, shown: names.length > 1 }
}

/** The machine to send: the one chosen while it can still be chosen, else none, so Seal's default decides. */
export function chosenMachine(p: MachinePicker, chosen: string | null): string | null {
  return p.shown && chosen !== null && p.names.includes(chosen) ? chosen : null
}
