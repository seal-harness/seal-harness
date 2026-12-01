import { useId, useState } from 'react'
import { buildSchedule, DEFAULT_CHOICE, describeSchedule, readChoice, timeProblem, type HelperChoice } from '../../core/automation/cron'
import { REFUSED } from '../../core/automation/preview'
import { Check, Cross } from '../settings/icons'
import { FieldError } from './FieldError'
import { Chevron } from './icons'
import { dateTime } from './time'
import { useSchedulePreview } from './useSchedulePreview'
import { withCurrent } from './zones'

const FIXED = { position: 'fixed', zIndex: 10 } as const
const WIDE = { width: 640 }
const NEXT = { gridTemplateColumns: '120px 1fr' }
const TIMES = { display: 'flex', flexDirection: 'column' } as const
const OFTEN: { often: HelperChoice['often']; label: string }[] = [
  { often: 'day', label: 'Every day' },
  { often: 'weekdays', label: 'Weekdays' },
  { often: 'week', label: 'Every week' },
  { often: 'month', label: 'Every month' },
  { often: 'hours', label: 'Every few hours' },
]
const WEEKDAYS = [1, 2, 3, 4, 5, 6, 0].map((d) => ({ d, label: ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'][d] }))
const DAYS = Array.from({ length: 31 }, (_, i) => i + 1)
const HOURS = [1, 2, 3, 4, 6, 8, 12]

/**
 * Builds the schedule text from plain choices. It shows what the text means,
 * and Seal's next three runs and its verdict on the time zone when this
 * server can say; nothing about either is worked out here.
 */
export function ScheduleHelperDialog({ schedule, timezone, zones, zoneCanBeBlank, onUse, onCancel }: {
  schedule: string
  timezone: string
  zones: readonly string[]
  zoneCanBeBlank: boolean
  onUse: (schedule: string, timezone: string) => void
  onCancel: () => void
}) {
  const id = useId()
  const [c, setC] = useState<HelperChoice>(() => readChoice(schedule) ?? DEFAULT_CHOICE)
  const [zone, setZone] = useState(timezone)
  const [details, setDetails] = useState(false)
  const set = (patch: Partial<HelperChoice>) => setC({ ...c, ...patch })
  const built = buildSchedule(c)
  const badTime = timeProblem(c.time)
  const words = built ? describeSchedule(built) : null
  const preview = useSchedulePreview(built ?? '', zone)
  const refused = preview?.phase === 'refused' ? (preview.code === 'unknown_time_zone' ? REFUSED.timezone : REFUSED.schedule) : null
  return (
    <div className="scrim" style={FIXED}>
      <div className="dialog" role="dialog" aria-modal="true" aria-labelledby={`${id}t`} style={WIDE} onKeyDown={(e) => { if (e.key === 'Escape') onCancel() }}>
        <div className="dialog-body" style={{ gap: 20 }}>
          <div className="col-4"><h2 id={`${id}t`} className="t-head">Set up the schedule</h2><p className="muted">Pick when it should run. Seal writes the schedule for you.</p></div>
          <div className="field">
            <span className="field-label" id={`${id}o`}>How often</span>
            <div className="row" role="group" aria-labelledby={`${id}o`} style={{ flexWrap: 'wrap' }}>
              {OFTEN.map((o, i) => (
                <button key={o.often} type="button" className={c.often === o.often ? 'chip is-active' : 'chip'} aria-pressed={c.often === o.often} autoFocus={i === 0} onClick={() => set({ often: o.often })}>{o.label}</button>
              ))}
            </div>
            <span className="hint">Every week and Every month also ask for the day. Days 29 to 31 skip shorter months. Every few hours follows the clock, so the gap around midnight can differ.</span>
          </div>
          <div className="row-16" style={{ alignItems: 'flex-start' }}>
            {c.often === 'week' ? (
              <div className="field"><label htmlFor={`${id}w`}>Day</label>
                <select id={`${id}w`} className="select" value={c.weekday} onChange={(e) => set({ weekday: Number(e.target.value) })}>{WEEKDAYS.map(({ d, label }) => <option key={d} value={d}>{label}</option>)}</select></div>
            ) : null}
            {c.often === 'month' ? (
              <div className="field"><label htmlFor={`${id}d`}>Day of the month</label>
                <select id={`${id}d`} className="select" value={c.monthDay} onChange={(e) => set({ monthDay: Number(e.target.value) })}>{DAYS.map((d) => <option key={d} value={d}>{d}</option>)}</select></div>
            ) : null}
            {c.often === 'hours' ? (
              <div className="field"><label htmlFor={`${id}h`}>Every</label>
                <select id={`${id}h`} className="select" value={c.everyHours} onChange={(e) => set({ everyHours: Number(e.target.value) })}>{HOURS.map((h) => <option key={h} value={h}>{h === 1 ? '1 hour' : `${h} hours`}</option>)}</select></div>
            ) : null}
            <div className="field" style={{ width: 160 }}>
              <label htmlFor={`${id}a`}>{c.often === 'hours' ? 'Starting at' : 'At what time'}</label>
              <input id={`${id}a`} className={badTime ? 'input is-bad' : 'input'} type="text" inputMode="numeric" maxLength={5} autoComplete="off" value={c.time} onChange={(e) => set({ time: e.target.value })}
                aria-invalid={badTime ? true : undefined} aria-describedby={badTime ? `${id}ae` : `${id}ah`} />
              {badTime ? <FieldError id={`${id}ae`} text={badTime} /> : <span className="hint" id={`${id}ah`}>{c.often === 'hours' ? 'Only the minutes count; runs start at midnight' : '24-hour time'}</span>}
            </div>
            <div className="field grow">
              <label htmlFor={`${id}z`}>Time zone</label>
              <select id={`${id}z`} className="select" value={zone} onChange={(e) => setZone(e.target.value)}>
                {zoneCanBeBlank ? <option value="">UTC</option> : null}
                {withCurrent(zones, zone).map((z) => <option key={z} value={z}>{z}</option>)}
              </select>
            </div>
          </div>
          {built && words && refused ? (
            <div className="card" role="alert">
              <div className="card-row"><span className="mark mark-bad" role="img" aria-label="Not usable"><Cross size={10} /></span><span className="t-head">{refused}</span></div>
            </div>
          ) : built && words ? (
            <div className="card">
              <div className="card-row"><span className="mark mark-ok" role="img" aria-label="Valid"><Check /></span><span className="t-head">Runs {words.charAt(0).toLowerCase()}{words.slice(1)}, {zone || 'UTC'}</span></div>
              {preview ? (
                <div className="card-row">
                  <div className="kv" style={NEXT}>
                    <span className="muted">Next three runs</span>
                    <span role="status" style={TIMES}>
                      {preview.phase === 'ok' && preview.nextRuns.length > 0 ? preview.nextRuns.map((t) => <span key={t}>{dateTime(t) ?? t}</span>)
                        : preview.phase === 'ok' ? <span>None. Seal finds no date it runs on in the next year.</span>
                        : preview.phase === 'failed' ? <span className="muted">Not known. Seal didn't answer.</span>
                        : <span className="muted">Asking Seal…</span>}
                    </span>
                  </div>
                </div>
              ) : null}
              <button type="button" className="details in-card" aria-expanded={details} onClick={() => setDetails(!details)}>
                <Chevron open={details} />
                <span className="strong nowrap">Technical details</span><span className="muted wrap">The same schedule in the short text form, for copying</span>
              </button>
              {details ? <div className="card-row"><code className="mono">{built}</code></div> : null}
            </div>
          ) : null}
        </div>
        <div className="dialog-actions">
          <span className="hint" style={{ marginRight: 'auto' }}>Nothing changes until you save the schedule.</span>
          <button type="button" className="btn" onClick={onCancel}>Cancel</button>
          <button type="button" className="btn btn-primary" disabled={!built || refused !== null} onClick={() => built && onUse(built, zone)}>Use this schedule</button>
        </div>
      </div>
    </div>
  )
}
