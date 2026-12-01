import type { AuthStatus } from '../../core/api/auth'
import type { GateFailure, PasskeySupport } from '../../core/auth/gate'
import { WrongAddress } from './linkParts'
import { BusyLabel, Details, FailCard, Frame, Heading, Notice, Tries } from './parts'

const ENROL = 'seal access-control enroll'
const RESET = 'seal access-control reset --yes'

function BelongsTo({ status }: { status: AuthStatus }) {
  if (!status.rp_id) return null
  return (
    <p className="hint">
      Your passkey belongs to <span className="code">{status.rp_id}</span>. It only works when this page is opened at that address.
    </p>
  )
}

function SignInFailure({ failure, status }: { failure: GateFailure; status: AuthStatus }) {
  if (failure.kind === 'cancelled') {
    return (
      <FailCard
        title="The browser did not give Seal a passkey"
        details={{ summary: 'The passkey prompt ended without a result. Nothing was sent to the server.', lines: ['No request was sent.'] }}
      >
        <p>The passkey prompt was closed, or this device has no passkey for {status.rp_id ? <span className="code">{status.rp_id}</span> : 'this address'}. You are not signed in, and nothing was changed.</p>
        <Tries>
          <li>Select Sign in with a passkey again and finish the browser prompt.</li>
          <li>Use a passkey from another device: choose the phone or security key option in the prompt.</li>
          <li>No passkey left? In a terminal on the machine that runs Seal, run <span className="code">{ENROL}</span> to get a new link.</li>
        </Tries>
      </FailCard>
    )
  }
  const message = 'message' in failure ? failure.message : 'Seal did not accept the passkey.'
  return (
    <FailCard
      title={failure.kind === 'unknown' ? 'Seal did not answer in time' : 'Seal did not sign you in'}
      details={{ summary: failure.kind === 'unknown' ? 'The sign-in request got no answer.' : 'The server refused the sign-in.', lines: [message] }}
    >
      <p>You are not signed in. {failure.kind === 'unknown' ? 'The request may not have reached Seal.' : message}</p>
      <Tries><li>Select Sign in with a passkey again.</li></Tries>
    </FailCard>
  )
}

/** Signed out of a gateway that has passkeys. */
export function SignIn({ status, support, address, busy, failure, onSignIn, onAddDevice }: {
  status: AuthStatus
  support: PasskeySupport
  /** This page's address, e.g. `http://192.168.1.20:8080`. */
  address: string
  busy: boolean
  failure: GateFailure | null
  onSignIn: () => void
  onAddDevice: () => void
}) {
  return (
    <Frame
      subtitle="Sign in"
      foot={<span className="hint">No passkey on this device and no link? In a terminal on the machine that runs Seal, run <span className="code">{ENROL}</span> to create an enrolment link. Lost every passkey? Stop Seal, then run <span className="code">{RESET}</span> to set access up again.</span>}
    >
      <Heading eyebrow="Welcome back" title="Sign in to Seal Harness">
        This page is protected. Use the passkey you registered here: Touch ID, Windows Hello or a security key.
      </Heading>
      <div className="onb-content">
        <WrongAddress status={status} address={address} />
        {support !== 'ok' ? (
          <Notice title="Passkeys are not available here">
            <p>{support === 'insecure'
              ? 'Browsers only allow passkeys on a page served over HTTPS or on the computer that runs Seal. Open Seal over HTTPS or at localhost.'
              : 'This browser cannot use passkeys. Try another browser.'}</p>
          </Notice>
        ) : null}
        <div className="row-16">
          <button type="button" className="btn btn-primary" disabled={busy || support !== 'ok'} onClick={onSignIn}>
            <BusyLabel busy={busy} idle="Sign in with a passkey" working="Waiting for your passkey…" />
          </button>
          <button type="button" className="btn btn-quiet" disabled={busy} onClick={onAddDevice}>Add this device with an enrolment link</button>
        </div>
        {failure ? <SignInFailure failure={failure} status={status} /> : null}
        <BelongsTo status={status} />
        {failure ? null : <Details summary="How sign-in works. Your passkey never leaves this device." lines={[
          'The browser signs a one-time challenge from Seal with your passkey.',
          'Seal checks the signature with the public key it stored when you registered.',
        ]} />}
      </div>
    </Frame>
  )
}
