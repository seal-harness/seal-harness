import { createContext, useContext, type ReactNode } from 'react'
import type { HealthSummary } from '../../core/health/summary'
import type { ProblemsSummary } from '../../core/problems/summary'
import type { Store } from '../../core/store'
import { useStore } from '../bind/core'

export type ProblemsStores = { summary: Store<ProblemsSummary>; health: Store<HealthSummary | null> }

const Ctx = createContext<ProblemsStores | null>(null)

/** Hands the Problems count and the health summary to the top bar and the pages. */
export function ProblemsProvider({ stores, children }: { stores: ProblemsStores; children: ReactNode }) {
  return <Ctx.Provider value={stores}>{children}</Ctx.Provider>
}

export function useProblemsStores(): ProblemsStores {
  const s = useContext(Ctx)
  if (!s) throw new Error('useProblemsStores outside ProblemsProvider')
  return s
}

export function useProblemsSummary(): ProblemsSummary {
  return useStore(useProblemsStores().summary)
}

/** A count as the badge shows it. */
export const badgeCount = (n: number): string => (n > 99 ? '99+' : String(n))
