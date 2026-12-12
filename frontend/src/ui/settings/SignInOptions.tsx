import type { ReactNode } from 'react'
import type { RepoSignIn } from '../../core/api/repos'
import { SIGN_IN } from '../../core/settings/repos'

const KINDS: RepoSignIn[] = ['pat', 'deploy_key', 'machine_user']

/**
 * How Seal signs in, as option rows. Without `onChange` the rows only show
 * the stored choice, with `note` (or the default) saying why. `kinds`
 * limits the rows offered.
 */
export function SignInOptions({ value, onChange, id, note, kinds = KINDS }: {
  value: RepoSignIn
  onChange?: (k: RepoSignIn) => void
  id: string
  note?: ReactNode
  kinds?: readonly RepoSignIn[]
}) {
  return (
    <div className="field" role="radiogroup" aria-labelledby={`${id}L`} aria-describedby={onChange ? undefined : `${id}H`}>
      <span className="field-label" id={`${id}L`}>How Seal signs in</span>
      {kinds.map((k) => (
        <label key={k} className={`option${k === value ? ' is-selected' : ''}`}>
          <input type="radio" name={id} checked={k === value} disabled={!onChange} onChange={() => onChange?.(k)} />
          <span className="strong nowrap">{SIGN_IN[k].label}</span>
          <span className="muted clip">{SIGN_IN[k].about}</span>
        </label>
      ))}
      {onChange ? null : (
        <span className="hint" id={`${id}H`}>
          {note ?? "The sign-in can't be changed here: switching in place deletes the old key before the new one is stored. To switch, remove this repository and add it again with the new sign-in."}
        </span>
      )}
    </div>
  )
}
