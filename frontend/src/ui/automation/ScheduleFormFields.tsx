import { useState } from 'react'
import type { Agent } from '../../core/api/agents'
import type { Provider } from '../../core/api/providers'
import { describeSchedule } from '../../core/automation/cron'
import { agentChoices, modelChoices, providerChoices, type FieldProblems, type ScheduleFields } from '../../core/automation/schedules'
import { FieldError } from './FieldError'
import { ScheduleHelperDialog } from './ScheduleHelperDialog'
import { browserZones, withCurrent } from './zones'

/**
 * The fields shared by a schedule and a new one. `canBeBlank` says whether
 * UTC and the default agent can be chosen: once a schedule has a time zone
 * or an agent, Seal can't clear it.
 */
export function ScheduleFormFields({ f, problems, agents, providers, canBeBlank, onChange }: {
  f: ScheduleFields
  problems: FieldProblems
  /** Undefined while loading: a stored agent or provider isn't marked missing yet. */
  agents: readonly Agent[] | undefined
  providers: readonly Provider[] | undefined
  canBeBlank: { timezone: boolean; agentId: boolean }
  onChange: (patch: Partial<ScheduleFields>) => void
}) {
  const [zones] = useState(browserZones)
  const [helping, setHelping] = useState(false)
  const words = describeSchedule(f.schedule)
  const zone = f.timezone || 'UTC'
  const invalid = (k: keyof FieldProblems) => (problems[k] ? { 'aria-invalid': true as const, 'aria-describedby': `${k}Error` } : {})
  // A program schedule's agent, provider, model and message fields appear
  // only when the person asked for a session after the run. Toggling the box
  // hides, never erases: the typed values stay in the draft.
  const agentFieldsShown = f.kind === 'message' || f.messageAfter
  return (
    <>
      <div className="field">
        <label htmlFor="scName">Name</label>
        <input id="scName" className={problems.name ? 'input is-bad' : 'input'} type="text" autoComplete="off" value={f.name} onChange={(e) => onChange({ name: e.target.value })} {...invalid('name')} />
        {problems.name ? <FieldError id="nameError" text={problems.name} /> : null}
      </div>
      <div className="field">
        <label htmlFor="scCron">Schedule</label>
        <div className="row-12">
          <input id="scCron" className={problems.schedule ? 'input mono grow is-bad' : 'input mono grow'} type="text" autoComplete="off" spellCheck={false} value={f.schedule} onChange={(e) => onChange({ schedule: e.target.value })} aria-describedby="scCronWords" {...invalid('schedule')} />
          <button type="button" className="btn" onClick={() => setHelping(true)}>Help me set it up</button>
        </div>
        {problems.schedule ? <FieldError id="scheduleError" text={problems.schedule} />
          : <span className="hint" id="scCronWords">{words ? `Runs ${words.charAt(0).toLowerCase()}${words.slice(1)}, ${zone}.` : `Five parts: minute, hour, day of the month, month, day of the week. Times are in ${zone}.`}</span>}
      </div>
      <div className="field" role="radiogroup" aria-labelledby="scKindL">
        <span className="field-label" id="scKindL">What it runs</span>
        <div className="row-12">
          {(['message', 'program'] as const).map((k) => (
            <label key={k} className={f.kind === k ? 'option grow is-selected' : 'option grow'}>
              <input type="radio" name="scKind" checked={f.kind === k} onChange={() => onChange({ kind: k })} />
              <span className="strong">{k === 'message' ? 'Message an agent' : 'Run a program'}</span>
            </label>
          ))}
        </div>
      </div>
      {f.kind === 'program' ? (
        <>
          <div className="field">
            <label htmlFor="scProgram">Program</label>
            <input id="scProgram" className={problems.program ? 'input mono is-bad' : 'input mono'} type="text" autoComplete="off" spellCheck={false} placeholder="~/bin/check-mail" value={f.program} onChange={(e) => onChange({ program: e.target.value })} {...invalid('program')} />
            {problems.program ? <FieldError id="programError" text={problems.program} /> : <span className="hint" id="scProgramHint">A name, an absolute path, or a path starting with ~/. The program runs on the machine Seal runs on.</span>}
          </div>
          <div className="field">
            <label htmlFor="scArgs">Arguments</label>
            <input id="scArgs" className={problems.args ? 'input mono is-bad' : 'input mono'} type="text" autoComplete="off" spellCheck={false} value={f.args} onChange={(e) => onChange({ args: e.target.value })} {...invalid('args')} />
            {problems.args ? <FieldError id="argsError" text={problems.args} /> : <span className="hint" id="scArgsHint">Words separated by spaces. Nothing is interpreted by a shell: no quotes, variables, globs or ;. Optional.</span>}
          </div>
          <div className="field">
            <label htmlFor="scWorkdir">Working directory</label>
            <input id="scWorkdir" className={problems.workdir ? 'input mono is-bad' : 'input mono'} type="text" autoComplete="off" spellCheck={false} value={f.workdir} onChange={(e) => onChange({ workdir: e.target.value })} {...invalid('workdir')} />
            {problems.workdir ? <FieldError id="workdirError" text={problems.workdir} /> : <span className="hint" id="scWorkdirHint">Empty: your home directory. The program runs on the machine Seal runs on.</span>}
          </div>
          <div className="field">
            <label className="check"><input id="scMsgAfter" type="checkbox" checked={f.messageAfter} onChange={(e) => onChange({ messageAfter: e.target.checked })} aria-describedby="scMsgAfterHint" />Message the agent after the run</label>
            <span className="hint" id="scMsgAfterHint">
              {f.messageAfter
                ? 'A run that prints something starts a session with what was printed, then your message. A run that prints nothing starts no session.'
                : 'Off: the program runs without a session.'}
            </span>
          </div>
        </>
      ) : null}
      <div className="row-16">
        <div className="field grow">
          <label htmlFor="scZone">Time zone</label>
          <select id="scZone" className="select" value={f.timezone} onChange={(e) => onChange({ timezone: e.target.value })}>
            {canBeBlank.timezone ? <option value="">UTC</option> : null}
            {withCurrent(zones, f.timezone).map((z) => <option key={z} value={z}>{z}</option>)}
          </select>
        </div>
        {agentFieldsShown ? <div className="field grow">
          <label htmlFor="scAgent">Agent</label>
          <select id="scAgent" className="select" value={f.agentId} onChange={(e) => onChange({ agentId: e.target.value })}>
            {canBeBlank.agentId ? <option value="">Default agent</option> : null}
            {agentChoices(agents, f.agentId).map((g, i) => {
              const opts = g.choices.map((c) => <option key={c.value} value={c.value}>{c.text}</option>)
              return g.label === null ? opts : <optgroup key={`${g.label}-${i}`} label={g.label}>{opts}</optgroup>
            })}
          </select>
        </div> : null}
      </div>
      {agentFieldsShown ? (
        <>
          <div className="row-16">
            <div className="field grow">
              <label htmlFor="scProvider">Provider</label>
              <select id="scProvider" className="select" value={f.provider} onChange={(e) => onChange(e.target.value ? { provider: e.target.value } : { provider: '', model: '' })} aria-describedby="scProviderHint">
                <option value="">Default</option>
                {providerChoices(providers, f.provider).map((c) => <option key={c.value} value={c.value}>{c.text}</option>)}
              </select>
              <span className="hint" id="scProviderHint">Default: the agent's provider, else Seal's default.</span>
            </div>
            <div className="field grow">
              <label htmlFor="scModel">Model</label>
              <input id="scModel" className="input mono" type="text" autoComplete="off" spellCheck={false} list="scModelList" value={f.model}
                disabled={!f.provider && !f.model} placeholder="Default" onChange={(e) => onChange({ model: e.target.value })} aria-describedby="scModelHint" />
              <datalist id="scModelList">
                {modelChoices(providers, f.provider).map((m) => <option key={m} value={m} />)}
              </datalist>
              <span className="hint" id="scModelHint">{f.provider ? 'Pick a suggestion or type a model name. Empty: the default model.' : 'Choose a provider first.'}</span>
            </div>
          </div>
          <div className="field">
            <label htmlFor="scMsg">Message to the agent</label>
            <textarea id="scMsg" className={problems.message ? 'textarea is-bad' : 'textarea'} rows={3} value={f.message} onChange={(e) => onChange({ message: e.target.value })} aria-describedby="scMsgHint" {...invalid('message')} />
            {problems.message ? <FieldError id="messageError" text={problems.message} /> : <span className="hint" id="scMsgHint">Up to 4,000 characters. It can't start with /.</span>}
          </div>
        </>
      ) : null}
      <div className="field">
        <label className="check"><input type="checkbox" checked={f.oneShot} onChange={(e) => onChange({ oneShot: e.target.checked })} aria-describedby="scOnceHint" />Run once, then switch off</label>
        <span className="hint" id="scOnceHint">After its first run the schedule switches itself off and is kept.</span>
      </div>
      {helping ? (
        <ScheduleHelperDialog
          schedule={f.schedule}
          timezone={f.timezone}
          zones={zones}
          zoneCanBeBlank={canBeBlank.timezone}
          onUse={(schedule, timezone) => { onChange({ schedule, timezone }); setHelping(false) }}
          onCancel={() => setHelping(false)}
        />
      ) : null}
    </>
  )
}
