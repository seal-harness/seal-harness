import type { WireEntry } from '../wire/entry'

/** What a fork at `at` starts with: the entries within the first `at` conversation lines. */
export function copiedEntries(entries: readonly WireEntry[], at: number): WireEntry[] {
  return entries.filter((e) => e.convLen !== null && e.convLen <= at)
}
