import { createContext, useContext, type ReactNode } from 'react'
import type { Result } from '../../core/api/client'

/** What the app frame knows about this browser's access: whether protection is off, and how to sign out. */
export type ShellAccess = {
  /** Passkey protection is off: anyone who can reach this address can use Seal. */
  open: boolean
  /** Ends this browser's sign-in; null when it isn't signed in with a passkey. */
  signOut: (() => Promise<Result<unknown>>) | null
}

const AccessContext = createContext<ShellAccess>({ open: false, signOut: null })

export function AccessProvider({ value, children }: { value: ShellAccess; children: ReactNode }) {
  return <AccessContext.Provider value={value}>{children}</AccessContext.Provider>
}

export function useAccess(): ShellAccess {
  return useContext(AccessContext)
}
