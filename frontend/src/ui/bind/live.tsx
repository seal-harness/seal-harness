import { createContext, useContext, type ReactNode } from 'react'
import type { LiveConnection } from '../../core/stream/live'

const LiveContext = createContext<LiveConnection | null>(null)

/** Hands the app's one live connection to the pages. */
export function LiveProvider({ live, children }: { live: LiveConnection; children: ReactNode }) {
  return <LiveContext.Provider value={live}>{children}</LiveContext.Provider>
}

export function useLive(): LiveConnection {
  const live = useContext(LiveContext)
  if (!live) throw new Error('useLive outside LiveProvider')
  return live
}
