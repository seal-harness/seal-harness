import type { AutomationSection } from '../../core/routes'
import { useLayout } from '../shell/layout'
import { TwoSteps } from '../settings/steps'
import { SettingsMenu } from '../settings/SubNav'
import { ChannelsPage } from './ChannelsPage'
import { SchedulesPage } from './SchedulesPage'

const ROW = { flexDirection: 'row' } as const

/** Automation, in the settings menu: schedules that message an agent, and chat channels. */
export function AutomationPage({ section = 'schedules' }: { section?: AutomationSection }) {
  const { slim } = useLayout()
  const label = section === 'channels' ? 'Channels' : 'Schedules'
  return (
    <main className="main" style={slim ? undefined : ROW} aria-label="Automation">
      <SettingsMenu active={section} />
      <TwoSteps key={section} label={label}>{section === 'channels' ? <ChannelsPage /> : <SchedulesPage />}</TwoSteps>
    </main>
  )
}
