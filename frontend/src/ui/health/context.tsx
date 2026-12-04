import { createContext, useContext, type ReactNode } from 'react'
import type { HealthSummary } from '../../core/health/summary'
import type { Store } from '../../core/store'

const Ctx = createContext<Store<HealthSummary | null> | null>(null)

/** Hands the server's health summary to the top bar's status and the status page. */
export function HealthProvider({ store, children }: { store: Store<HealthSummary | null>; children: ReactNode }) {
  return <Ctx.Provider value={store}>{children}</Ctx.Provider>
}

export function useHealthStore(): Store<HealthSummary | null> {
  const s = useContext(Ctx)
  if (!s) throw new Error('useHealthStore outside HealthProvider')
  return s
}
