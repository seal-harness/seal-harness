import { useState } from 'react'
import type {
  ConnectionTest, HostKeyInfo, KeyPassphraseSource, MachineDetail, PendingKey, TestMachineBody,
} from '../../core/api/machines'
import type { Result } from '../../core/api/client'
import {
  emptyMachineForm, machineAuthProblem, newMachineProblem, type MachineForm,
} from '../../core/machines/machines'

/**
 * What the Add-machine form needs from whichever page owns it: the Settings
 * Machines page (which also keeps a selection) or the setup wizard's writer
 * (which does not). Structurally satisfied by both.
 */
export type MachineCreateApi = {
  create(f: MachineForm, taken: readonly string[]): Promise<Result<MachineDetail>>
  createPendingKey(name: string): Promise<Result<PendingKey>>
  discardPendingKey(name: string, token: string): Promise<Result<null>>
  classifyKey(key: string): Promise<Result<string | null>>
  test(name: string, passphrase?: KeyPassphraseSource, body?: TestMachineBody): Promise<Result<ConnectionTest>>
}

/**
 * The state that gates the Add-machine form on a passed Test connection, shared
 * by Settings' NewMachineEditor and the setup wizard's machine page.
 *
 * The one rule this owns: a machine may only be added once Seal has actually
 * reached it. `tested` is the probe key the last successful test ran against, so
 * editing anything a test depends on withdraws the pass rather than letting a
 * stale one stand for a machine that has since changed.
 *
 * `writer` is the creation half of the machines page (`createMachineWriter`):
 * the wizard has no machine selection, and Settings keeps its own.
 */
export function useAddMachineForm(
  writer: MachineCreateApi,
  taken: readonly string[],
  onTyped: (typed: boolean) => void = () => {},
) {
  const [form, setForm] = useState<MachineForm>(emptyMachineForm)
  const [tested, setTested] = useState<string | null>(null)
  // A passphrase the human gave for this encrypted key. Held here rather than in
  // the form so it is not re-rendered into the page, and passed to the test so
  // answering the prompt retries immediately instead of leaving them stuck.
  const [keyPass, setKeyPass] = useState<KeyPassphraseSource | undefined>(undefined)
  const [askingPass, setAskingPass] = useState(false)
  // Bumped when a passphrase arrives, so the test re-runs by itself.
  const [testRetry, setTestRetry] = useState(0)
  // An unpinned host key is a question for the human: show its fingerprint,
  // then retry the test with the confirmation that pins it.
  const [hostKeyAsk, setHostKeyAsk] = useState<HostKeyInfo | null>(null)
  const [confirmHostKey, setConfirmHostKey] = useState<string | undefined>(undefined)

  const probeKey = JSON.stringify([
    form.name.trim(), form.host.trim(), form.user.trim(), form.port.trim(), form.workspace.trim(),
    form.auth, form.key.trim(), form.pendingKey?.token ?? '', form.password !== '',
    form.passwordRevision, form.clearKey,
  ])

  const edit = (f: MachineForm) => {
    setForm(f)
    // A different key or auth mode means a different passphrase; asking again
    // is honest. A different host means the old fingerprint is not this host's.
    if (f.key !== form.key || f.auth !== form.auth) setKeyPass(undefined)
    if (f.host !== form.host) setConfirmHostKey(undefined)
    onTyped(f.name !== '' || f.host !== '' || f.user !== '' || f.workspace !== '')
  }

  const problem = newMachineProblem(form, taken) ?? machineAuthProblem(form, false)
  const mustTest = tested !== probeKey

  /** Back to an empty form (after an add): nothing tested, nothing typed. */
  const reset = () => {
    setForm(emptyMachineForm())
    setTested(null)
    setKeyPass(undefined)
    setConfirmHostKey(undefined)
    setHostKeyAsk(null)
    onTyped(false)
  }

  /** Answer the passphrase prompt with a source; the test then retries itself. */
  const answerPassphrase = (source: KeyPassphraseSource) => {
    setAskingPass(false)
    setKeyPass(source)
    setTestRetry((n) => n + 1)
  }

  /**
   * A fresh unpinned-key prompt means the previous confirmation is not this
   * host's: clear it so a stale fingerprint is never re-sent on the retry.
   */
  const askHostKey = (info: HostKeyInfo) => {
    setHostKeyAsk(info)
    setConfirmHostKey(undefined)
  }

  /** Confirm the unpinned host key's fingerprint and retry with it. */
  const confirmHost = (fingerprint: string) => {
    setConfirmHostKey(fingerprint)
    setHostKeyAsk(null)
    setTestRetry((n) => n + 1)
  }

  return {
    form, edit, problem, mustTest, probeKey, reset,
    tested, setTested,
    keyPass, askingPass, setAskingPass, answerPassphrase,
    testRetry, hostKeyAsk, setHostKeyAsk, confirmHostKey, askHostKey, confirmHost,
    writer,
    onTested: (ok: boolean) => setTested(ok ? probeKey : null),
  }
}

