import type { Schedule } from '../../core/api/schedules'
import { scheduleState } from '../../core/automation/schedules'
import { Check, Cross } from '../settings/icons'
import { Circle } from './icons'

export function ScheduleStatePill({ schedule, push }: { schedule: Schedule; push?: boolean }) {
  const st = scheduleState(schedule)
  const at = push ? ' push' : ''
  if (st.kind === 'failing') {
    const n = `${st.failures} ${st.failures === 1 ? 'failure' : 'failures'}`
    return <span className={`pill pill-bad${at}`}><Cross size={10} />{st.enabled ? n : `Off after ${n}`}</span>
  }
  return st.kind === 'on'
    ? <span className={`pill pill-ok${at}`}><Check size={10} />On</span>
    : <span className={`pill${at}`}><Circle />Off</span>
}
