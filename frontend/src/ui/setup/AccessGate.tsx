import { useEffect, type ReactNode } from 'react'
import { gateScreen, needsLink, type Gate, type PasskeySupport } from '../../core/auth/gate'
import { useStore } from '../bind/core'
import { watchEnrolLink } from '../platform/enrolLink'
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
    // Coming back after making a link in the terminal checks again.
    const onFocus = () => { if (gate.get().busy === null) void gate.refresh() }
    window.addEventListener('focus', onFocus)
    return () => { stop(); window.removeEventListener('focus', onFocus); gate.dispose() }
  }, [gate])

  switch (screen.kind) {
    case 'pass':
      return <>{children({ protected: screen.protected })}</>
    case 'checking':
      return <Frame subtitle="Checking access"><p className="hint" aria-live="polite">Checking access…</p></Frame>
    case 'unreachable':
      return <Unreachable host={window.location.host} lastTried={state.lastTried} checking={state.load === 'checking'} onRetry={() => void gate.refresh()} />
  }
  const status = state.status
  if (status === null) return null
  if (screen.kind === 'sign-in') {
    return <SignIn status={status} support={support} busy={state.busy === 'sign-in'} failure={state.failure}
      onSignIn={() => void gate.signIn()} onAddDevice={() => gate.addDevice(true)} />
  }
  return (
    <PasskeyStep
      mode={screen.mode} status={status} support={support} address={window.location.origin}
      needsLink={needsLink(state)} busy={state.busy} failure={state.failure}
      onRegister={() => void gate.register()} onWaive={() => void gate.waive()}
      onCheckAgain={() => void gate.refresh()} onLeave={() => gate.dropLink()}
    />
  )
}
