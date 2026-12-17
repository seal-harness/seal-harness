import { useEffect, useState } from 'react'
import type { ApiError } from '../../core/api/client'
import type { Machine } from '../../core/api/machines'
import type { SetupStep } from '../../core/api/setup'
import { createMachinesPage, type MachinesPage } from '../../core/machines/machines'
import { usePorts, useStore } from '../bind/core'
import { HostKeyPrompt, MachineFields, SshAuthentication, TestConnection } from '../machines/MachineFields'
import { useAddMachineForm } from '../machines/useAddMachineForm'
import { BusyLabel, Frame, Heading, Notice, type RailStep } from './parts'
import { progress } from './rail'
import { authField, machineFieldsProblem, MUST_TEST, type MachineForm } from '../../core/machines/machines'

/** The wizard's own machines writer: no selection state (the wizard has none). */
function makeWriter(page: MachinesPage) {
  return {
    create: (f: Parameters<MachinesPage['create']>[0], taken: readonly string[]) => {
      const problem = taken.includes(f.name.trim()) ? `A machine called ${f.name.trim()} already exists.` : null
      return problem ? Promise.resolve({ ok: false as const, error: { kind: 'refused' as const, message: problem } }) : page.create(f)
    },
    createPendingKey: page.createPendingKey, discardPendingKey: page.discardPendingKey,
    classifyKey: page.classifyKey, test: page.test,
  }
}

export function MachineStep({ rail, step, reach, allowLocalhost, recorded, hardened, busy, failure, defaultFailed, onRecord, onStage, onAdded, onContinue, onSkip, onReopen, onReload }: {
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
  onRecord: (allow: boolean) => void
  onStage: (allow: boolean | null) => void
  onAdded: (name: string) => void
  onContinue: () => void
  onSkip: () => void
  onReopen: () => void
  onReload: () => void
}) {
  const ports = usePorts()
  const [page] = useState(() => createMachinesPage(ports))
  const list = useStore(page.list)
  const secrets = useStore(page.secretNames)
  useEffect(() => { void page.list.reload() }, [page])
  const writer = makeWriter(page)
  const taken = (list.data ?? []).map((m) => m.name)
  const a = useAddMachineForm(writer, taken)
  const [formVisible, setFormVisible] = useState(true)
  const [added, setAdded] = useState<Machine[]>([])
  const [adding, setAdding] = useState(false)
  const [choice, setChoice] = useState<boolean | null>(null)
  const { form, edit, problem, mustTest } = a
  const unreadable = step?.code === 'machines_unreadable'
  useEffect(() => { if (a.askingPass) page.loadSecretNames() }, [a.askingPass, page])

  const add = async () => {
    if (adding) return
    setAdding(true)
    const r = await a.writer.create(form, taken)
    setAdding(false)
    if (!r.ok) return
    onAdded(r.value.name)
    const d = r.value
    setAdded((xs) => [...xs, { name: d.name, host: d.host, user: d.user, port: d.port, workspace: d.workspace, isDefault: d.isDefault, isLocal: d.isLocal, selectable: true, reason: null, summary: `${d.host} · ${d.user}` }])
    a.reset()
    setFormVisible(false)
    onReload()
  }

  const formShown = formVisible && !unreadable
  const primary = formShown ? (
    <button type="button" className="btn btn-primary" disabled={problem !== null || mustTest || adding} aria-describedby="mw-why" onClick={() => void add()}>
      <BusyLabel busy={adding} idle="Add machine" working="Adding…" />
    </button>
  ) : (
    <button type="button" className="btn btn-primary" onClick={onContinue}>Continue</button>
  )

  return (
    <Frame
      subtitle="First-run setup"
      steps={rail}
      foot={
        <>
          {primary}
          {!formShown ? <button type="button" className="btn" onClick={() => setFormVisible(true)}>Add another machine</button> : null}
          <button type="button" className="btn" disabled={adding} onClick={onSkip}>Not now</button>
        </>
      }
    >
      <Heading eyebrow="Step 5 of 5" progress={progress(5, Boolean(failure))} title="Add a machine">
        Seal can run a session’s commands and files on another machine it reaches over SSH. Optional: you can add one later in Settings.
      </Heading>
      <div className="onb-content">
        {/* The one-time local-execution choice. */}
        <div className="field">
          <span className="field-label" id="local-exec-label" tabIndex={-1}>Where may sessions run commands?</span>
          {!recorded && !hardened ? (
            <div role="radiogroup" aria-labelledby="local-exec-label" className="col">
              <label className={`option${choice === true ? ' is-selected' : ''}`}>
                <input type="radio" name="local-exec" checked={choice === true} disabled={busy} aria-describedby="local-exec-warn"
                  onChange={() => { setChoice(true); onStage(true) }} />
                <span>On this machine, and on the machines you add</span>
                <span className="pill pill-warn">Not recommended</span>
              </label>
              <Notice title="Running commands on this machine is not isolated">
                Commands run beside Seal itself, with your files and your keys: a mistake reaches this machine. A separate machine is a real boundary. Pick this only if you have no other machine to use.
              </Notice>
              <label className={`option${choice === false ? ' is-selected' : ''}`}>
                <input type="radio" name="local-exec" checked={choice === false} disabled={busy || reach === 0} aria-describedby={reach === 0 ? 'local-exec-why' : undefined}
                  onChange={() => { setChoice(false); onStage(false) }} />
                <span>Only on the machines you add</span>
              </label>
              {reach === 0 ? (
                <span className="hint" id="local-exec-why">Add a machine and test it first: with local execution off, sessions can only run on a machine Seal has reached.</span>
              ) : null}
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
            {added.map((m) => (
              <li key={m.name} className="card-row">
                <span className="strong mono clip">{m.name}</span>
                <span className="muted grow wrap">{m.summary}</span>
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
    </Frame>
  )
}

function unsavedBody(f: MachineForm) {
  const port = f.port.trim()
  return {
    name: f.name.trim(), host: f.host.trim(), user: f.user.trim(),
    ...(port ? { port: Number(port) } : {}), workspace: f.workspace.trim(),
    ...authField(f),
  }
}
