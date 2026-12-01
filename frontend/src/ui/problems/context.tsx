import { createContext, useContext, type ReactNode } from 'react'
import type { ProblemsSummary } from '../../core/problems/summary'
import type { Store } from '../../core/store'
import { useStore } from '../bind/core'

const Ctx = createContext<Store<ProblemsSummary> | null>(null)

/** Hands the Problems count to the top bar and the page. */
export function ProblemsProvider({ store, children }: { store: Store<ProblemsSummary>; children: ReactNode }) {
  return <Ctx.Provider value={store}>{children}</Ctx.Provider>
}

export function useProblemsSummary(): ProblemsSummary {
  const s = useContext(Ctx)
  if (!s) throw new Error('useProblemsSummary outside ProblemsProvider')
  return useStore(s)
}

/** A count as the badge shows it. */
export const badgeCount = (n: number): string => (n > 99 ? '99+' : String(n))
