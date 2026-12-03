import { useEffect, useMemo, type ReactNode } from 'react'
import { gateScreen, needsLink, type Gate, type PasskeySupport } from '../../core/auth/gate'
import { useStore } from '../bind/core'
import { watchEnrolLink } from '../platform/enrolLink'
import { AccessProvider, type ShellAccess } from '../shell/access'
import { Frame } from './parts'
import { PasskeyStep } from './PasskeyStep'
import { SignIn } from './SignIn'
import { Unreachable } from './Unreachable'

/**
 * Stands in front of the app until this browser may use it: signed in with a
 * passkey, or passkey protection turned off. Sign-in is a state, not a page,
 * so the address the person opened is still there afterwards.
 */
export function AccessGate({ gate, support, children }: {
  gate: Gate
  support: PasskeySupport
  children: (access: { protected: boolean }) => ReactNode
}) {
  const state = useStore(gate)
  const screen = gateScreen(state)

  useEffect(() => {
    const stop = watchEnrolLink((token) => gate.useLink(token))
    void gate.refresh()
    // Once the app is open, checked again only when a request or the stream
    // says sign-in was lost.
    const unfollow = gate.follow()
    return () => { stop(); unfollow(); gate.dispose() }
  }, [gate])

  // In front of the app, coming back to the window (after making a link in
  // the terminal, say) checks again by itself.
  const passed = screen.kind === 'pass'
  useEffect(() => {
    if (passed) return
    const again = () => { if (gate.get().busy === null && !gate.get().checking) void gate.refresh() }
    window.addEventListener('focus', again)
    return () => window.removeEventListener('focus', again)
  }, [gate, passed])

  const signedIn = state.status?.state === 'passkey' && state.status.authenticated
  const access = useMemo<ShellAccess>(() => ({
    open: state.status?.state === 'open',
    signOut: signedIn ? () => gate.signOut() : null,
  }), [gate, state.status?.state, signedIn])

  switch (screen.kind) {
    case 'pass':
      return <AccessProvider value={access}>{children({ protected: screen.protected })}</AccessProvider>
    case 'checking':
      return <Frame subtitle="Checking access"><p className="hint" aria-live="polite">Checking access…</p></Frame>
    case 'unreachable':
      return <Unreachable host={window.location.host} lastTried={state.lastTried} checking={state.checking} onRetry={() => void gate.refresh()} />
  }
  const status = state.status
  if (status === null) return null
  if (screen.kind === 'sign-in') {
    return <SignIn status={status} support={support} address={window.location.origin} busy={state.busy === 'sign-in'} failure={state.failure}
      onSignIn={() => void gate.signIn()} onAddDevice={() => gate.addDevice(true)} />
  }
  return (
    <PasskeyStep
      mode={screen.mode} status={status} support={support} address={window.location.origin}
      needsLink={needsLink(state)} busy={state.busy} failure={state.failure}
      onRegister={() => void gate.register()} onWaive={() => void gate.waive()}
      onCheckAgain={() => void gate.refresh()} onLeave={() => gate.dropLink()}
      hasLink={state.token !== null} onUseLink={(token) => { gate.useLink(token); void gate.refresh() }}
    />
  )
}
