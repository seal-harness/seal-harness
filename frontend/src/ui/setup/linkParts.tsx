import { useId, useState, type FormEvent } from 'react'
import type { AuthStatus } from '../../core/api/auth'
import { wrongAddress } from '../../core/auth/gate'
import { normaliseToken } from '../../core/auth/passkey'
import { Notice } from './parts'

/** This page was opened at another address than the one passkeys are checked at: say so, and link the right one. */
export function WrongAddress({ status, address }: { status: AuthStatus; address: string }) {
  const right = wrongAddress(status, address)
  if (right === null) return null
  return (
    <Notice title="Open Seal at its own address">
      <p>You opened <span className="code">{address}</span>, but passkeys are checked at <span className="code">{right}</span>. They only work there.</p>
      <p><a href={right}>Open {right}</a></p>
    </Notice>
  )
}

/** A field for the enrolment link, or the code in it, copied from the terminal. */
export function LinkField({ replacing, onUse }: { replacing: boolean; onUse: (token: string) => void }) {
  const id = useId()
  const [text, setText] = useState('')
  const token = normaliseToken(text)
  const submit = (e: FormEvent) => {
    e.preventDefault()
    if (!token) return
    onUse(token)
    setText('')
  }
  return (
    <form className="field" onSubmit={submit}>
      <label htmlFor={id}>{replacing ? 'Another enrolment link or code' : 'Enrolment link or code'}</label>
      <div className="row-12">
        <input id={id} className="input grow" type="text" autoComplete="off" spellCheck={false} value={text}
          placeholder="Paste what seal access-control enroll printed" aria-describedby={`${id}-hint`} onChange={(e) => setText(e.target.value)} />
        <button type="submit" className="btn btn-sm" disabled={!token}>Use it</button>
      </div>
      <span className="hint" id={`${id}-hint`}>{replacing
        ? 'Replaces the link this page was opened with.'
        : 'Paste the whole link, or only the code after enroll=.'}</span>
    </form>
  )
}

/** The link this page was opened with is in use; another one can replace it. */
export function LinkReceived({ onUse }: { onUse: (token: string) => void }) {
  const [replacing, setReplacing] = useState(false)
  if (replacing) return <LinkField replacing onUse={(t) => { setReplacing(false); onUse(t) }} />
  return (
    <p className="hint">
      Enrolment link received. There is nothing to type.{' '}
      <button type="button" className="btn btn-sm btn-quiet" onClick={() => setReplacing(true)}>Use a different link</button>
    </p>
  )
}
