import { createContext, useContext, useSyncExternalStore, type ReactNode } from 'react'
import type { Ports } from '../../core/ports'
import type { Store } from '../../core/store'

const PortsContext = createContext<Ports | null>(null)

export function PortsProvider({ ports, children }: { ports: Ports; children: ReactNode }) {
  return <PortsContext.Provider value={ports}>{children}</PortsContext.Provider>
}

export function usePorts(): Ports {
  const ports = useContext(PortsContext)
  if (!ports) throw new Error('usePorts outside PortsProvider')
  return ports
}

export function useStore<T>(store: Store<T>): T {
  return useSyncExternalStore(store.subscribe, store.get)
}
