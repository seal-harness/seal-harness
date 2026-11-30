import type { TranscriptView } from '../../core/transcript/session'
import { MessageRow } from './MessageRow'

export function Transcript({ view, agent }: { view: TranscriptView; agent: string }) {
  return (
    <section className="transcript" aria-label="Messages">
      {view.rows.map((row) => <MessageRow key={row.key} row={row} agent={agent} />)}
    </section>
  )
}
