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
  // When local is not usable and there is exactly one other machine, that
  // machine is the only possible choice, so it is the default too.
  const localName = usable.find((m) => m.isLocal)?.name ?? null
  const soleName = names.length === 1 ? names[0]! : null
  const defaultName = l?.defaultName ?? localName ?? soleName
  return { names, defaultName, shown: names.length > 1 }
}

/** The machine to send: the one chosen while it can still be chosen, else none, so Seal's default decides. */
export function chosenMachine(p: MachinePicker, chosen: string | null): string | null {
  if (p.shown) return chosen !== null && p.names.includes(chosen) ? chosen : null
  // The picker is hidden when there is nothing to choose between, but a hidden
  // picker still has to name the only usable machine. Sending nothing here left
  // a session with no machine (the implicit `local` default is not available
  // when allow_localhost is false), so its first tool call failed with
  // NoMachineSelected.
  return p.names.length === 1 ? p.names[0]! : null
}
