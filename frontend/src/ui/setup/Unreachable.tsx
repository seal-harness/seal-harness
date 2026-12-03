import { clockTime, FailCard, Frame, Heading, Tries } from './parts'

/** The server gave no answer to the access check. The gate keeps trying by itself. */
export function Unreachable({ host, lastTried, checking, onRetry }: { host: string; lastTried: number | null; checking: boolean; onRetry: () => void }) {
  return (
    <Frame subtitle="Not connected" foot={<span className="hint">This page reconnects by itself. To try now, select Try again.</span>}>
      <Heading eyebrow="Not connected" title="This page cannot reach Seal">
        The browser asked the Seal server at <span className="code">{host}</span> and got no answer. Nothing was changed.
      </Heading>
      <div className="onb-content">
        <FailCard
          title="The Seal server did not answer"
          meta={lastTried !== null ? `Last tried ${clockTime(lastTried)}` : undefined}
          details={{ summary: 'The access check got no usable answer from the server.', lines: ['GET /api/auth/status: no answer, or the server failed'] }}
          actions={
            <button type="button" className="btn btn-sm btn-primary" disabled={checking} onClick={onRetry}>
              {checking ? 'Trying…' : 'Try again'}
            </button>
          }
        >
          <Tries>
            <li>Check that Seal is running. On the machine that hosts it, run <span className="code">seal serve</span> in a terminal.</li>
            <li>Check the address in the address bar. A wrong port or a typing mistake gives the same result.</li>
            <li>Check the network: are you on the same network or VPN as that machine?</li>
          </Tries>
        </FailCard>
      </div>
    </Frame>
  )
}
