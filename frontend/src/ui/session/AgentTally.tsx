import type { Tally } from '../../core/subagents/panel'

/**
 * The three counters on the Sub-agents button.
 *
 * Each counter is a coloured dot and its number, and each carries the number
 * and the word as its accessible name — so the colour is never the only thing
 * telling a person what the count means. A counter whose count is zero is not
 * drawn at all (not drawn empty, not drawn disabled), and with every counter
 * zero the whole tally draws nothing, which is how the button knows to be
 * absent when a session started no agents.
 *
 * `unknown` is the exception: it is drawn as a muted figure after the three
 * dots, because a row with no recorded state must still be accounted for. The
 * design's invariant is `counters + unknown = rows`, and showing the remainder
 * is what makes that checkable at a glance.
 */
export function AgentTally({ counts }: { counts: Tally }) {
  const counters = [
    { n: counts.running, word: 'running', colour: 'var(--acc)' },
    { n: counts.done, word: 'done', colour: 'var(--ok)' },
    { n: counts.failed, word: 'failed', colour: 'var(--bad)' },
  ].filter((c) => c.n > 0)

  if (counters.length === 0 && counts.unknown === 0) return null

  return (
    <span className="agent-tally">
      {counters.map((c) => (
        <span key={c.word} className="agent-tally-count" title={`${c.n} ${c.word}`} aria-label={`${c.n} ${c.word}`}>
          <span className="agent-tally-dot" aria-hidden="true" style={{ background: c.colour }} />
          <span aria-hidden="true">{c.n}</span>
        </span>
      ))}
      {counts.unknown > 0
        ? (
            <span className="agent-tally-count t-meta" title={`${counts.unknown} unknown`} aria-label={`${counts.unknown} unknown`}>
              <span aria-hidden="true">·</span>
              <span aria-hidden="true">{counts.unknown}</span>
            </span>
          )
        : null}
    </span>
  )
}
