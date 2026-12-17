import type { RailStep } from './parts'

export type SetupStepId = 'passkey' | 'vault' | 'provider' | 'repository' | 'machines'

const STEPS: { id: SetupStepId; title: string; todo: string }[] = [
  { id: 'passkey', title: 'Protect this page', todo: 'Passkey' },
  { id: 'vault', title: 'Create your vault', todo: 'Where keys are kept' },
  { id: 'provider', title: 'Choose a provider', todo: 'Who runs the model' },
  { id: 'repository', title: 'Add a repository', todo: 'Optional' },
  { id: 'machines', title: 'Add a machine', todo: 'Optional' },
]

/**
 * The five setup steps around the current one. `done` gives the hint for each
 * finished step; `failed` may name what failed. Each row carries its `id`, so a
 * page can give a finished step a back link by name rather than by position.
 *
 * Choosing a provider and connecting it are one task, done on one page, so
 * "Connect it" is not a step of its own.
 */
export function setupRail(
  current: SetupStepId | 'done',
  done: Partial<Record<SetupStepId, { hint: string; tone?: RailStep['tone'] }>>,
  failed: boolean | string = false,
): RailStep[] {
  const at = current === 'done' ? STEPS.length : STEPS.findIndex((s) => s.id === current)
  return STEPS.map((s, i) => {
    if (i < at) return { id: s.id, title: s.title, state: 'done', hint: done[s.id]?.hint ?? 'Done', tone: done[s.id]?.tone }
    if (i === at) return { id: s.id, title: s.title, state: failed ? 'failed' : 'current', hint: typeof failed === 'string' ? failed : failed ? 'Needs attention' : 'You are here', tone: failed ? 'warn' : undefined }
    return { id: s.id, title: s.title, state: 'todo', hint: s.todo }
  })
}

/** The progress bar for step `n` (1–5). A failing step marks its own cell. */
export const progress = (n: number, failed = false): ('on' | 'bad' | 'off')[] =>
  STEPS.map((_, i) => (i + 1 < n ? 'on' : i + 1 === n ? (failed ? 'bad' : 'on') : 'off'))
