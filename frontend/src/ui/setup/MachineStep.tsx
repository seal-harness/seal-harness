import { useEffect, useState } from 'react'
import type { ApiError } from '../../core/api/client'
import type { Machine } from '../../core/api/machines'
import type { SetupStep } from '../../core/api/setup'
import { createMachineWriter, createMachinesPage } from '../../core/machines/machines'
import { usePorts, useStore } from '../bind/core'
import { HostKeyPrompt, MachineFields, SshAuthentication, TestConnection, unsavedBody } from '../machines/MachineFields'
import { useAddMachineForm } from '../machines/useAddMachineForm'
import { ConfirmDialog } from '../settings/ConfirmDialog'
import { BusyLabel, Frame, Heading, Notice, type RailStep } from './parts'
import { progress } from './rail'
import { machineFieldsProblem, MUST_TEST } from '../../core/machines/machines'

export function MachineStep({ rail, step, reach, allowLocalhost, recorded, hardened, busy, failure, defaultFailed, choice, onRecord, onStage, onAdded, onContinue, onSkip, onReopen, onReload }: {
  rail: RailStep[]
  step: SetupStep | undefined
  /** How many machines Seal has actually reached (a passed Test connection). */
  reach: number
  allowLocalhost: boolean
  recorded: boolean
  hardened: boolean
  busy: boolean
  failure: ApiError | null
  defaultFailed: boolean
  /** The answer staged in the flow: nothing is written until Record. */
  choice: boolean | null
  onRecord: (allow: boolean) => void
  onStage: (allow: boolean | null) => void
  onAdded: (name: string) => void
  onContinue: () => void
  onSkip: () => void
  onReopen: () => void
  onReload: () => void
}) {
  const ports = usePorts()
  // The machine list and the creation writer: no selection (the wizard has no
  // machine selection of its own — Settings keeps that).
  const [page] = useState(() => createMachinesPage(ports))
  const list = page.list
  const secrets = useStore(page.secretNames)
  const [writer] = useState(() => createMachineWriter(ports, () => list.reload()))
  useEffect(() => { void list.reload() }, [list])
  const listState = useStore(list)
  const taken = (listState.data ?? []).map((m) => m.name)
  const a = useAddMachineForm(writer, taken)
  const [formVisible, setFormVisible] = useState(true)
  // A machine added in this visit, and whether Seal reached it again once it
  // was saved. Only a saved machine records its operating system (§2.5), and
  // that recorded fact is what `reached_machines` counts.
  const [added, setAdded] = useState<{ machine: Machine; reach: 'testing' | 'yes' | 'no' }[]>([])
  const [adding, setAdding] = useState(false)
  const [pendingLeave, setPendingLeave] = useState<(() => void) | null>(null)
  const { form, edit, problem, mustTest } = a
  const unreadable = step?.code === 'machines_unreadable'
  useEffect(() => { if (a.askingPass) page.loadSecretNames() }, [a.askingPass, page])

  const add = async () => {
    if (adding) return
    setAdding(true)
    const r = await a.writer.create(form, taken)
    if (!r.ok) { setAdding(false); return }
    const d = r.value
    setAdded((xs) => [...xs, {
      machine: { name: d.name, host: d.host, user: d.user, port: d.port, workspace: d.workspace, isDefault: d.isDefault, isLocal: d.isLocal, selectable: true, reason: null, summary: `${d.host} · ${d.user}` },
      reach: 'testing',
    }])
    a.reset()
    setFormVisible(false)
    // Test the saved row. The form's own Test connection ran before the
    // machine existed, and an unsaved machine never has its OS recorded — so
    // without this a freshly added machine is not counted as reached. No
    // body: the stored row is what is tested. A password machine still says
    // so, or the gateway would test it as one with no credentials at all.
    const t = await a.writer.test(d.name, undefined, d.auth === 'password' ? { auth: 'password' } : undefined)
    const reached = t.ok && t.value.ok
    setAdded((xs) => xs.map((x) => (x.machine.name === d.name ? { ...x, reach: reached ? 'yes' : 'no' } : x)))
    setAdding(false)
    // Read the setup state again, so `reached_machines` reflects the test.
    onAdded(d.name)
  }

  const localOff = hardened || (recorded && !allowLocalhost)
  const leave = (go: () => void) => () => {
    if (localOff && reach === 0) setPendingLeave(() => go)
    else go()
  }

  const formShown = formVisible && !unreadable
  const primary = formShown ? (
    <button type="button" className="btn btn-primary" disabled={problem !== null || mustTest || adding} aria-describedby="mw-why" onClick={() => void add()}>
      <BusyLabel busy={adding} idle="Add machine" working="Adding…" />
    </button>
  ) : (
    <button type="button" className="btn btn-primary" onClick={leave(onContinue)}>Continue</button>
  )

  return (
    <Frame
      subtitle="First-run setup"
      steps={rail}
      foot={
        <>
          {primary}
          {!formShown ? <button type="button" className="btn" onClick={() => setFormVisible(true)}>Add another machine</button> : null}
          {formShown && added.length > 0 ? <button type="button" className="btn" onClick={leave(onContinue)}>Continue</button> : null}
          {added.length === 0 ? <button type="button" className="btn" disabled={adding} onClick={leave(onSkip)}>Not now</button> : null}
        </>
      }
    >
      <Heading eyebrow="Step 4 of 5" progress={progress(4, Boolean(failure))} title="Add a machine">
        Seal can run a session’s commands and files on another machine it reaches over SSH. Optional: you can add one later in Settings.
      </Heading>
      <div className="onb-content">
        {/* The one-time local-execution choice. */}
        <div className="field">
          <span className="field-label" id="local-exec-label" tabIndex={-1}>Allow models to execute code on the harness machine?</span>
          {!recorded && !hardened ? (
            <div role="radiogroup" aria-labelledby="local-exec-label" className="col">
              <label className={`option${choice === true ? ' is-selected' : ''}`}>
                <input type="radio" name="local-exec" checked={choice === true} disabled={busy} aria-describedby="local-exec-warn"
                  onChange={() => onStage(true)} />
                <span>Yes — allow models to execute code on this machine</span>
                <span className="pill pill-warn">Not recommended</span>
              </label>
              <Notice title="Executing models’ code on this machine is unsafe">
                This allows mistakes made by the AI to delete or corrupt important data, or even tamper with the harness itself. If you choose this, Seal Harness cannot give you the kind of protections it was designed to provide.
              </Notice>
              <label className={`option${choice === false ? ' is-selected' : ''}`}>
                <input type="radio" name="local-exec" checked={choice === false} disabled={busy}
                  onChange={() => onStage(false)} />
                <span>No — only on the machines you add</span>
              </label>
              <div className="row-12">
                <button type="button" className="btn" disabled={busy || choice === null}
                  onClick={() => { if (choice !== null) onRecord(choice) }}>
                  <BusyLabel busy={busy} idle="Record this choice" working="Recording…" />
                </button>
                <span className="hint">Recorded once. Changing it later means editing allow_localhost in ~/.seal/security.toml and restarting Seal.</span>
              </div>
              {failure ? (
                <div className="col-4">
                  <span className="field-error" role="alert">{failure.message}</span>
                  {failure.code === 'vault_locked' || failure.code === 'vault_not_open'
                    ? <button type="button" className="btn" onClick={onReopen}>Reopen the vault</button>
                    : null}
                </div>
              ) : null}
            </div>
          ) : (
            <span className="muted">
              {hardened
                ? 'This build has no local executor: commands can only run on machines you add.'
                : allowLocalhost
                  ? 'Recorded: commands may run on this machine and on the machines you add.'
                  : 'Recorded: commands run only on the machines you add.'}
              {defaultFailed ? ' No machine is the default yet: choose one in Settings, Machines.' : ''}
            </span>
          )}
        </div>

        {unreadable ? (
          <Notice title="Seal could not read its list of machines">
            <p className="muted">{step?.detail ?? 'The list of machines could not be read.'}</p>
            <div className="row-12"><button type="button" className="btn" onClick={onReload}>Check again</button></div>
          </Notice>
        ) : null}

        {added.length > 0 ? (
          <ul className="card" aria-label="Machines you added" style={{ listStyle: 'none', margin: 0, padding: 0 }}>
            {added.map(({ machine: m, reach: r }) => (
              <li key={m.name} className="card-row">
                <span className="strong mono clip">{m.name}</span>
                <span className="muted grow wrap">
                  {m.summary}
                  {r === 'no' ? ' · Added, but Seal could not reach it again.' : ''}
                </span>
                <span className="pill pill-acc">Added</span>
              </li>
            ))}
          </ul>
        ) : null}

        {formVisible && !unreadable ? (
          <>
            <div className="field">
              <label htmlFor="mw-name">Name</label>
              <input id="mw-name" className="input mono" value={form.name} disabled={adding}
                onChange={(e) => edit({ ...form, name: e.target.value })} />
            </div>
            <MachineFields form={form} onChange={edit} disabled={adding} />
            <SshAuthentication page={a.writer} name={form.name.trim()} form={form} onChange={edit}
              existing={false} passwordSet={false}
              canCreateKey={form.name.trim() !== '' && machineFieldsProblem(form) === null}
              needsPassphrase={a.askingPass} passphraseBusy={false} secrets={secrets}
              onCancelPassphrase={() => a.setAskingPass(false)} onSubmitPassphrase={a.answerPassphrase} />
            <TestConnection key={a.testRetry} page={a.writer} name={form.name.trim()} disabled={problem !== null}
              body={unsavedBody(form)} keyPassphrase={a.keyPass} confirmHostKey={a.confirmHostKey}
              autoRun={a.testRetry} onNeedsPassphrase={() => a.setAskingPass(true)}
              onNeedsHostKey={a.askHostKey} onTested={(r) => a.onTested(r.ok)} />
            <span className="hint" id="mw-why">{problem ?? (mustTest ? MUST_TEST : 'Nothing is stored until you add it.')}</span>
          </>
        ) : null}

        {a.hostKeyAsk ? (
          <HostKeyPrompt info={a.hostKeyAsk} busy={false} onCancel={() => a.setHostKeyAsk(null)}
            onConfirm={() => { if (a.hostKeyAsk) a.confirmHost(a.hostKeyAsk.fingerprint) }} />
        ) : null}
      </div>
      {pendingLeave ? (
        <ConfirmDialog title="No machine can run tools yet" confirm="Continue without a machine"
          onConfirm={() => { const go = pendingLeave; setPendingLeave(null); go() }} onCancel={() => setPendingLeave(null)}>
          <p className="muted">Local execution is turned off and no machine has been added and verified yet. You will not be able to run any tool calls until a machine has been specified.</p>
        </ConfirmDialog>
      ) : null}
    </Frame>
  )
}
