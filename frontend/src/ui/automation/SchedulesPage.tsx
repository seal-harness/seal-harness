import { useState } from 'react'
import { createSchedulesPage, scheduleWords } from '../../core/automation/schedules'
import { shown } from '../../core/settings/selection'
import { usePorts, useStore } from '../bind/core'
import { ItemRow } from '../settings/ItemRow'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from '../settings/states'
import { useLeaveGuard } from '../settings/useLeaveGuard'
import { ScheduleEditor } from './ScheduleEditor'
import { ScheduleStatePill } from './ScheduleStatePill'

export function SchedulesPage() {
  const ports = usePorts()
  const [page] = useState(() => createSchedulesPage(ports))
  const state = useStore(page.list)
  const chosen = useStore(page.selection)
  const drafts = useStore(page.drafts)
  useLeaveGuard(Object.keys(drafts.items).length > 0)
  const schedules = state.data ?? []
  const sel = shown(chosen, schedules.map((s) => s.id))
  const open = sel.kind === 'item' ? schedules.find((s) => s.id === sel.id) : undefined
  return (
    <>
      <ListColumn title="Schedules" noun="Schedules" state={{ phase: state.phase, hasData: state.data !== undefined }} count={schedules.length}>
        {schedules.length === 0 ? (
          <ListEmpty title="No schedules yet" text="A schedule sends a message to an agent at set times, such as every morning at 08:00. Each run opens its own session." />
        ) : schedules.map((s) => (
          <ItemRow key={s.id} title={s.name} meta={scheduleWords(s)} active={s === open} onOpen={() => page.selection.choose({ kind: 'item', id: s.id })}>
            <ScheduleStatePill schedule={s} push />
            {drafts.items[s.id] ? <span className="unsaved">Unsaved</span> : null}
          </ItemRow>
        ))}
      </ListColumn>
      {open ? <ScheduleEditor key={open.id} schedule={open} page={page} />
        : state.data !== undefined ? <EditorEmpty text="Nothing to show yet. A new schedule opens here." />
        : state.phase === 'failed' ? <EditorLoadFailed what="schedules" error={state.error} onRetry={page.list.reload} />
        : <EditorLoading text="Loading schedules…" />}
    </>
  )
}
