/**
 * What is open in the transcript: a small resolver over derived inputs, so a
 * level change cannot reach anything it does not derive.
 *
 * Two rules make the whole feature safe to reason about:
 *
 *   FOLD — everything that decides what is open is either DERIVED (the level,
 *   the turn's `running` state, `pinned`, the floor) or TAGGED with the level it
 *   was made at, so a stale map is inert by construction. Nothing that decides
 *   what is open lives as a plain entry in a map that gets cleared.
 *
 *   MONOTONE — for a fixed set of choices, everything open at a position stays
 *   open at the next one up. `turnFloor` never lowers as the level rises, and an
 *   item is open exactly when its own `minLevel` is at or below that floor.
 *
 * A person's own choices are kept in `OverrideMap`, tagged with the level they
 * were made at: `liveOverrides` returns them only at that level, so a map left
 * over from another position reveals nothing rather than being trusted.
 */

/** Open or closed, by the id of the item the person chose. */
export type Overrides = ReadonlyMap<string, boolean>

/**
 * A person's choices, valid only at the level they were made at. A stale map is
 * inert by construction: `liveOverrides` returns nothing from it.
 */
export type OverrideMap = { level: number; map: Overrides; version: number }

/** Nothing chosen. */
const EMPTY: Overrides = new Map()

/** The choices that apply at `level`: the map's own if it was made there, else none. */
export function liveOverrides(m: OverrideMap | null, level: number): Overrides {
  return m !== null && m.level === level ? m.map : EMPTY
}

export type ResolveInput = {
  /** The lowest position at which this item is open by default. */
  minLevel: number
  /** The person's choices at this level, already filtered through `liveOverrides`. */
  overrides: Overrides
  /** This item holds focus or a selection, so it is never folded away. */
  pinned: boolean
  /** The id this item's own choice is kept under. */
  id: string
  /**
   * The turn's floor at this level: 1 for a turn shown as a conversation, 2 for
   * one whose work is shown, whatever its rows say. A turn's own control and its
   * `running` state both arrive through here, so neither is a separate input the
   * fold ceremony could forget to carry.
   */
  floor: number
}

/** Whether this item is open: the person's choice, else focus, else the turn's floor. */
export function resolveOpen(i: ResolveInput): boolean {
  return i.overrides.get(i.id) ?? (i.pinned || i.floor >= i.minLevel)
}

/** Whether a turn's work is shown at all, before anything in the turn is consulted. */
export function turnOpen(level: number, overrides: Overrides, turnId: string): boolean {
  return overrides.get(`turn:${turnId}`) ?? level >= 2
}

/**
 * The lowest position at which any item in this turn may be open.
 *
 * 2 while the turn is running, so a reply the reader watched arrive cannot
 * vanish when they move the level mid-turn; 2 while the turn's work is shown;
 * otherwise 1, the conversation shape. Derived from `running`, so no change of
 * level can clear it.
 */
export function turnFloor(level: number, overrides: Overrides, turnId: string, running: boolean): number {
  if (running) return Math.max(level, 2)
  return turnOpen(level, overrides, turnId) ? Math.max(level, 2) : 1
}

/**
 * Everything that decides what is open, computed ONCE per fold and carried as
 * one value, so the range re-anchored before a change and the render after it
 * cannot disagree about what the page holds.
 */
export type FoldBundle = {
  level: number
  overrides: OverrideMap | null
  /** Keys AND step ids the reader is using, sampled from the DOM before the change. */
  pinned: readonly string[]
  /** The row and step a link leads to, used only to scroll there. */
  anchor: { key: string; step: string | null } | null
  /** A turn is being written, so its finished replies stay as shown. Derived from the live row. */
  running: boolean
  /** Finished replies drawn under the key they had while being written. */
  replaced: ReadonlyMap<string, string>
  /** Bumped on every fold; the key the render's memo is kept under. */
  version: number
}
