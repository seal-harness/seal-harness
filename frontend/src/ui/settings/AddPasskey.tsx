import { useState } from 'react'
import { isLoopback, type AccessPage } from '../../core/settings/access'
import { useStore } from '../bind/core'
import { copyText } from '../platform/clipboard'
import { Check, Warn } from './icons'
import { clockTime } from './results'
import { BackToList } from './steps'

const NARROW = { maxWidth: 640 }

function Problem({ text }: { text: string }) {
  return <span className="row warn" role="alert"><Warn /><span>{text}</span></span>
}

/** Make a one-time link for another device. The link is shown in its real form and kept only on this page. */
function LinkPart({ page }: { page: AccessPage }) {
  const link = useStore(page.link)
  const status = useStore(page.status)
  const origin = status?.origin ?? null
  const [copied, setCopied] = useState<boolean | null>(null)
  const make = (replace: boolean) => { setCopied(null); void page.makeLink(replace) }
  return (
    <>
      <div className="col">
        <span className="t-head">On another device</span>
        <span className="muted">Make a one-time link and open it on the phone or computer that should get a passkey. Your browser asks you to confirm with a passkey you already have.</span>
      </div>
      {link.phase === 'ready' ? (
        <div className="field">
          <label htmlFor="pkLink">One-time link</label>
          {link.url ? (
            <div className="row-12">
              <input id="pkLink" className="input mono grow" type="text" value={link.url} readOnly />
              <button type="button" className="btn" onClick={() => void copyText(link.url ?? '').then(setCopied)}>Copy link</button>
            </div>
          ) : (
            <>
              <span className="warn">Seal has no address set, so it could not write the link out. Build it by hand: the address you open Seal at, then <span className="mono">/#enroll=</span> and this token. Or set the address with <span className="mono">seal access-control configure</span> and make a new link.</span>
              <label htmlFor="pkToken">One-time token</label>
              <div className="row-12">
                <input id="pkToken" className="input mono grow" type="text" value={link.token} readOnly onFocus={(e) => e.currentTarget.select()} />
                <button type="button" className="btn" onClick={() => void copyText(link.token).then(setCopied)}>Copy token</button>
              </div>
            </>
          )}
          <div className="row-16" role="status">
            {copied === true ? <span className="result"><Check />Copied</span> : copied === false ? <span className="warn">The browser did not allow copying. Select the link and copy it by hand.</span> : null}
            <span className="strong">{link.expiresAt === null ? 'One use' : `Valid until ${clockTime(link.expiresAt)}, one use`}</span>
          </div>
          <span className="hint">Anyone who opens the link in time can add a passkey. Send it only to yourself. Leaving this page forgets the link here; it keeps working until it is used or runs out.</span>
          <div><button type="button" className="btn btn-sm" onClick={() => make(true)}>Make a new link instead</button> <span className="hint">The link above then stops working.</span></div>
          <span className="hint">Open the address exactly as written: another scheme, port or spelling of the host makes a passkey that can't sign in here. Clipboard managers and clipboard sync can read a copied link.</span>
          {isLoopback(origin) ? <span className="warn" role="note">Seal is only reachable at <span className="mono">{origin}</span>, so this link only opens in a browser on this computer. To add a phone, put Seal behind an HTTPS address and make a new link.</span> : null}
        </div>
      ) : (
        <div className="row-12">
          <button type="button" className="btn btn-primary" disabled={link.phase === 'working'} onClick={() => make(false)}>
            {link.phase === 'working' ? 'Waiting for your passkey…' : 'Make a one-time link'}
          </button>
          {link.phase === 'cancelled' ? <Problem text="The passkey prompt was closed, so no link was made." />
            : link.phase === 'failed' ? <Problem text={`No link was made: ${link.message}`} />
            : link.phase === 'unknown' ? <Problem text={`No answer from Seal, so it is not known whether a link was made: ${link.message}`} />
            : null}
        </div>
      )}
      {link.phase === 'waiting-elsewhere' ? (
        <div className="notice" style={NARROW}>
          <span className="warn" style={{ display: 'flex', height: 20, alignItems: 'center' }}><Warn /></span>
          <div className="col-4">
            <span className="t-label">A link made earlier is still waiting</span>
            <span className="muted">Only one link works at a time. A new one replaces it, and the old one stops working.</span>
            <div><button type="button" className="btn btn-sm" onClick={() => make(true)}>Make a new link instead</button></div>
          </div>
        </div>
      ) : null}
    </>
  )
}

/** Add a passkey: by link for another device, or in this browser. Removing or cancelling a link isn't offered. */
export function AddPasskey({ page, onDone }: { page: AccessPage; onDone: () => void }) {
  const here = useStore(page.addHere)
  const status = useStore(page.status)
  if (status !== null && !(status.state === 'passkey' && status.authenticated)) {
    return (
      <div className="editor">
        <div className="page-head"><BackToList /><h2 className="t-head">Add a passkey</h2></div>
        <div className="editor-body">
          <p className="muted" style={NARROW}>Access control is off, so a passkey can't be added from this page. To turn it on, run <span className="mono">seal access-control enroll</span> in a terminal on the machine that runs Seal Harness and open the link it prints.</p>
        </div>
      </div>
    )
  }
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">Add a passkey</h2>
        <span className="t-meta">For another device, or for this computer</span>
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <LinkPart page={page} />
          <div className="divider" />
          <div className="col">
            <span className="t-head">On this computer</span>
            <span className="muted">Register a second passkey in this browser, for example a security key next to the one you use now. No link is needed.</span>
          </div>
          <div className="row-12">
            <button type="button" className="btn" disabled={here.phase === 'working'} onClick={() => void page.addInThisBrowser()}>
              {here.phase === 'working' ? 'Waiting for your passkey…' : 'Add a passkey on this computer'}
            </button>
            {here.phase === 'done' ? <span className="result" role="status"><Check />Passkey added</span>
              : here.phase === 'cancelled' ? <Problem text="The passkey prompt was closed, so nothing was added." />
              : here.phase === 'failed' ? <Problem text={`Nothing was added: ${here.message}`} />
              : here.phase === 'unknown' ? <Problem text={`No answer from Seal, so it is not known whether the passkey was added: ${here.message}`} />
              : <span className="hint">Your browser asks you twice: once to confirm, once to make the new passkey.</span>}
          </div>
          {here.phase === 'done' ? <div><button type="button" className="btn btn-sm" onClick={onDone}>Show the list</button></div> : null}
        </div>
      </div>
    </div>
  )
}
