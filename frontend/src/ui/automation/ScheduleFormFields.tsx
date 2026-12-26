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
      <div className="row-16">
        <div className="field grow">
          <label htmlFor="scZone">Time zone</label>
          <select id="scZone" className="select" value={f.timezone} onChange={(e) => onChange({ timezone: e.target.value })}>
            {canBeBlank.timezone ? <option value="">UTC</option> : null}
            {withCurrent(zones, f.timezone).map((z) => <option key={z} value={z}>{z}</option>)}
          </select>
        </div>
        <div className="field grow">
          <label htmlFor="scAgent">Agent</label>
          <select id="scAgent" className="select" value={f.agentId} onChange={(e) => onChange({ agentId: e.target.value })}>
            {canBeBlank.agentId ? <option value="">Default agent</option> : null}
            {agentChoices(agents, f.agentId).map((g, i) => {
              const opts = g.choices.map((c) => <option key={c.value} value={c.value}>{c.text}</option>)
              return g.label === null ? opts : <optgroup key={`${g.label}-${i}`} label={g.label}>{opts}</optgroup>
            })}
          </select>
        </div>
      </div>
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
