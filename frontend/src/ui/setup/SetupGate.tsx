import { useEffect, useState, type ReactNode } from 'react'
import { sendMessage } from '../../core/api/sessions'
import { newSession } from '../../core/api/setup'
import { createSetupFlow, stepOf } from '../../core/setup/flow'
import { usePorts, useStore } from '../bind/core'
import { navigate } from '../shell/router'
import { ConnectStep } from './ConnectStep'
import { DoneStep } from './DoneStep'
import { FailCard, Frame } from './parts'
import { ProviderStep } from './ProviderStep'
import { providerName } from './providers'
import { setupRail } from './rail'
import { VaultStep } from './VaultStep'

/**
 * First-run setup, after the access gate. A browser that finds setup already
 * complete goes straight to the app; one that starts setup stays here until
 * the person leaves the last page.
 */
export function SetupGate({ isProtected, children }: { isProtected: boolean; children: ReactNode }) {
  const ports = usePorts()
  const [flow] = useState(() => createSetupFlow(ports))
  const s = useStore(flow)

  useEffect(() => {
    void flow.reload()
    // Coming back after starting Ollama in a terminal shows its new state.
    const onFocus = () => void flow.reload()
    window.addEventListener('focus', onFocus)
    return () => window.removeEventListener('focus', onFocus)
  }, [flow])

  if (s.open) return <>{children}</>
  if (s.page === null || s.data === null) {
    return (
      <Frame subtitle="First-run setup">
        {s.load === 'failed' && s.error ? (
          <div className="onb-content">
            <FailCard title="Seal did not report its setup state" actions={<button type="button" className="btn btn-sm btn-primary" onClick={() => void flow.reload()}>Try again</button>}
              details={{ summary: s.error.status ? `Answered with HTTP ${s.error.status}` : 'No answer', lines: [`GET /api/setup: ${s.error.message}`] }}>
              <div className="muted">{s.error.message}</div>
            </FailCard>
          </div>
        ) : <p className="hint" aria-live="polite">Checking setup…</p>}
      </Frame>
    )
  }

  const card = s.data.providers.find((c) => c.id === s.provider)
  const passkey = isProtected ? { hint: 'Passkey registered' } : { hint: 'Not protected', tone: 'warn' as const }
  const done = {
    passkey,
    vault: { hint: 'Vault open' },
    provider: { hint: card ? providerName(card) : 'Chosen' },
    connect: { hint: s.connect.phase === 'connected' ? 'Connected' : 'Saved, not tested', tone: s.connect.phase === 'connected' ? undefined : ('warn' as const) },
  }

  switch (s.page) {
    case 'vault':
      return <VaultStep rail={setupRail('vault', done, s.vaultFailure !== null)} step={stepOf(s.data, 'vault')} busy={s.vaultBusy} failure={s.vaultFailure}
        onCreate={(spec) => void flow.createVault(spec)} onReopen={() => void flow.reopenVault()} onReload={() => void flow.reload()} />
    case 'provider':
      return <ProviderStep rail={setupRail('provider', done)} providers={s.data.providers} selected={s.provider} loading={s.load === 'loading'}
        onSelect={flow.selectProvider} onContinue={flow.toConnect} onCheckAgain={() => void flow.reload()} />
    case 'connect':
      if (!card) return null
      return <ConnectStep rail={setupRail('connect', done, s.connect.phase === 'failed' || s.connect.phase === 'test-failed')} card={card} state={s.connect}
        onConnect={(input) => void flow.connect(input)} onTest={() => void flow.test()} onBack={flow.back} onFinish={() => void flow.finish()} />
    case 'done':
      return <DoneStep rail={setupRail('done', done)} data={s.data} isProtected={isProtected} card={card} connect={s.connect}
        onOpen={flow.enter}
        onSend={async (text) => {
          const created = await newSession(ports)
          if (!created.ok) return created.error.message
          const sent = await sendMessage(ports, created.value.session_id, text)
          if (!sent.ok) return sent.error.message
          navigate({ page: 'session', id: created.value.session_id })
          flow.enter()
          return null
        }} />
  }
}
