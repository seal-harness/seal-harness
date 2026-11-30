import { EditorEmpty } from '../settings/states'
import { AutomationNav, type AutomationSection } from './AutomationNav'

const ROW = { flexDirection: 'row' } as const

/** Automation: schedules that message an agent, and chat channels. */
export function AutomationPage({ section = 'schedules' }: { section?: AutomationSection }) {
  return (
    <main className="main" style={ROW} aria-label="Automation">
      <AutomationNav active={section} />
      <EditorEmpty text="" />
    </main>
  )
}
