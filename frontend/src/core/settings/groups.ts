/**
 * Seal's rule for agent and skill groups: a group becomes one folder name,
 * so it is a plain name of letters, digits, - and _, not starting with -,
 * at most 64 characters. An empty group means none.
 */
const GROUP = /^[A-Za-z0-9_][A-Za-z0-9_-]{0,63}$/

const RULE = 'A group is a plain name: letters, digits, dashes and underscores, not starting with a dash, at most 64 characters.'

/** Why a typed group can't be used, or null. Surrounding spaces don't count. */
export function groupProblem(group: string): string | null {
  const g = group.trim()
  return g === '' || GROUP.test(g) ? null : RULE
}

/**
 * The problem with a group field, or null. `saved` is the group the item
 * has now: one stored before the rule existed is kept as it is, but Seal
 * refuses to save the item with it, so the field asks for another.
 */
export function groupFieldProblem(group: string, saved: string | null): string | null {
  const problem = groupProblem(group)
  if (problem === null) return null
  return saved !== null && group.trim() === saved.trim()
    ? `The group "${saved.trim()}" is from before groups had to be plain names. Change it to save: letters, digits, dashes and underscores, not starting with a dash.`
    : problem
}
