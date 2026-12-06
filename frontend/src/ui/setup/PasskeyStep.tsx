import { useState } from 'react'
import type { AuthStatus } from '../../core/api/auth'
import type { GateFailure, PasskeySupport } from '../../core/auth/gate'
import { passkeysElsewhere } from '../../core/auth/gate'
import { LinkField, LinkReceived, WrongAddress } from './linkParts'
import { BusyLabel, CopyCommand, Details, FailCard, Frame, Heading, Notice, Tries } from './parts'
import { progress, setupRail } from './rail'

const ENROL = 'seal access-control enroll'

export type PasskeyStepProps = {
  mode: 'first' | 'add'
  status: AuthStatus
  support: PasskeySupport
  /** This page's address, e.g. `http://192.168.1.20:8080`. */
  address: string
  needsLink: boolean
  busy: null | 'sign-in' | 'register' | 'waive'
  failure: GateFailure | null
  onRegister: () => void
  onWaive: () => void
  onCheckAgain: () => void
  onLeave: () => void
  /** This tab holds an enrolment link's token. */
  hasLink?: boolean
  /** A link or code pasted by hand. */
  onUseLink?: (token: string) => void
}

function Failure({ failure, onCheckAgain }: { failure: GateFailure; onCheckAgain: () => void }) {
  switch (failure.kind) {
    case 'cancelled':
      return (
        <FailCard title="The browser closed the passkey prompt. Nothing was saved."
          details={{ summary: 'The passkey prompt ended without creating a passkey.', lines: ['No request was sent to finish registering.'] }}>
          <p>No passkey was registered and nothing was changed.</p>
          <Tries>
            <li>Select Register a passkey again and follow the browser prompt to the end.</li>
            <li>If no prompt appears, check that Touch ID or Windows Hello is switched on, or plug in your security key.</li>
            <li>Try another browser on this device. Some private windows block passkeys.</li>
          </Tries>
        </FailCard>
      )
    case 'link-refused':
    case 'no-link':
      return (
        <FailCard
          title={failure.kind === 'link-refused' ? 'Seal refused this enrolment link: it expired or was already used' : 'Seal needs an enrolment link to add a passkey'}
          details={{ summary: failure.kind === 'link-refused' ? 'The server no longer accepts the code in this link.' : 'The server asked for an enrolment link.', lines: ['POST /api/auth/register/options: refused'] }}
          actions={<button type="button" className="btn btn-sm btn-primary" onClick={onCheckAgain}>Check again</button>}
        >
          <p>Each link works once and for a short time. No passkey was registered and nothing was changed.</p>
          <Tries><li>In a terminal on the machine that runs Seal, create a new link:</li></Tries>
          <CopyCommand command={ENROL} />
          <Tries start={2}>
            <li>Open the link it prints, on this device, soon after you create it.</li>
            <li>If you already opened the new link in this window, select Check again.</li>
          </Tries>
        </FailCard>
      )
    case 'sign-in-first':
      return (
        <FailCard title="This device has to sign in first" details={{ summary: 'The server asked for an existing passkey.', lines: ['POST /api/auth/credentials/options: step-up required'] }}>
          <p>Seal already has a passkey. Sign in on a device that has one, or open a new enrolment link here.</p>
          <CopyCommand command={ENROL} />
        </FailCard>
      )
    default:
      return (
        <FailCard title={failure.kind === 'unknown' ? 'Seal did not answer in time' : 'The passkey was not registered'}
          details={{ summary: failure.kind === 'unknown' ? 'No answer; the request may not have reached Seal.' : 'The browser or the server refused.', lines: [failure.message] }}>
          <p>{failure.kind === 'unknown' ? 'Select Register a passkey to try again.' : failure.message}</p>
        </FailCard>
      )
  }
}

/** Register a passkey: first-run step 1, or adding this device with a link. */
export function PasskeyStep(p: PasskeyStepProps) {
  const [confirmSkip, setConfirmSkip] = useState(false)
  const first = p.mode === 'first'
  const canPrompt = p.support === 'ok'
  const registering = p.busy === 'register'
  const linkHidden = p.failure?.kind === 'link-refused' || p.failure?.kind === 'no-link'
  return (
    <Frame
      subtitle={first ? 'First-run setup' : 'Add this device'}
      steps={first ? setupRail('passkey', {}) : undefined}
      foot={<span className="hint">{first
        ? 'Without a passkey, anyone who can reach this address can use Seal. To add a passkey later, create a new link in the terminal.'
        : 'Enrolment links are created in a terminal on purpose: only someone with access to that machine can let a new device in.'}</span>}
    >
      <Heading eyebrow={first ? 'Step 1 of 5' : 'Add this device'} progress={first ? progress(1) : undefined} title={first ? 'Protect this page' : 'Add a passkey on this device'}>
        {first
          ? 'Anyone who can open this address can run commands through your agents. Register a passkey (Touch ID, Windows Hello or a security key) so only you can.'
          : <>This link lets you add one passkey for <span className="code">{p.status.origin ?? p.address}</span>. The passkey is made here and then signs you in from this device.</>}
      </Heading>
      <div className="onb-content">
        {first && passkeysElsewhere(p.status) ? (
          <Notice title="The passkeys Seal has were made for another address">
            <p>They were registered for {p.status.origin ? <span className="code">{p.status.origin}</span> : 'another address'}, so they can't sign in here. Register a new passkey to continue.</p>
          </Notice>
        ) : null}
        <WrongAddress status={p.status} address={p.address} />
        {p.support === 'insecure' ? (
          <Notice title="Passkeys are not available at this address">
            <p>Browsers only allow passkeys on a page served over HTTPS or on the computer that runs Seal, and this page is at <span className="code">{p.address}</span>.</p>
            <div className="t-label" style={{ marginTop: 4 }}>What to do</div>
            <ol className="muted" style={{ paddingLeft: 20 }}>
              <li>Open Seal over HTTPS and start setup there.</li>
              <li>Or open it on the machine that runs Seal, at <span className="code">localhost</span>.</li>
            </ol>
          </Notice>
        ) : p.support === 'unsupported' ? (
          <Notice title="This browser cannot use passkeys"><p>Try another browser on this device.</p></Notice>
        ) : null}
        {p.needsLink && !linkHidden ? (
          <Notice title="Open an enrolment link first">
            <p>To {first ? 'register a passkey' : 'add this device'}, Seal needs a one-time link. In a terminal on the machine that runs Seal, run:</p>
            <CopyCommand command={ENROL} />
            <p>Open the link it prints in this window, then select Check again. Or paste the link here.</p>
            <div><button type="button" className="btn btn-sm" onClick={p.onCheckAgain}>Check again</button></div>
            {p.onUseLink ? <LinkField replacing={false} onUse={p.onUseLink} /> : null}
          </Notice>
        ) : null}
        {p.hasLink && p.onUseLink ? <LinkReceived onUse={p.onUseLink} /> : null}
        <div className="row-16">
          <button type="button" className="btn btn-primary" disabled={!canPrompt || p.needsLink || p.busy !== null} onClick={p.onRegister}>
            <BusyLabel busy={registering} idle="Register a passkey" working="Waiting for your passkey…" />
          </button>
          {first ? (
            <button type="button" className="btn btn-quiet" disabled={p.busy !== null} aria-expanded={confirmSkip} onClick={() => setConfirmSkip(true)}>Continue without a passkey</button>
          ) : (
            <button type="button" className="btn btn-quiet" disabled={p.busy !== null} onClick={p.onLeave}>Not now</button>
          )}
        </div>
        {first && confirmSkip ? (
          <Notice title="Continue without a passkey?">
            <p>Anyone who can reach this address can then use Seal and run commands through your agents. This is only safe behind a firewall or VPN.</p>
            {p.needsLink ? <p className="hint">This also needs the enrolment link.</p> : null}
            <div className="row-12">
              <button type="button" className="btn btn-sm" disabled={p.needsLink || p.busy !== null} onClick={p.onWaive}>
                <BusyLabel busy={p.busy === 'waive'} idle="Continue unprotected" working="Turning protection off…" />
              </button>
              <button type="button" className="btn btn-sm btn-quiet" onClick={() => setConfirmSkip(false)}>Go back</button>
            </div>
          </Notice>
        ) : null}
        {p.failure ? <Failure failure={p.failure} onCheckAgain={p.onCheckAgain} /> : null}
        {p.needsLink && linkHidden && p.onUseLink ? <LinkField replacing={false} onUse={p.onUseLink} /> : null}
        {p.failure ? null : (
          <Details summary="How the passkey is checked. Nothing leaves this machine." lines={[
            'The browser makes the passkey on this device; Seal keeps only its public key.',
            `Passkeys are tied to an address: ${p.status.rp_id ?? 'the address in security.toml'}.`,
          ]} />
        )}
      </div>
    </Frame>
  )
}
