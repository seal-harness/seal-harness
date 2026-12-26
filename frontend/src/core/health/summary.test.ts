import type { HealthChecks } from '../api/health'
import { createFakePorts } from '../connection/fakePorts'
import type { ConnState } from '../connection/socket'
import type { HttpResponse } from '../ports'
import { createStore } from '../store'
import type { LiveConnection } from '../stream/live'
import type { Frame } from '../wire/stream'
import { checkRows, createHealthChecks, liveRow } from './checks'
import { createHealthSummary, healthLook } from './summary'

const tick = () => new Promise((r) => setTimeout(r))

const checks: HealthChecks = {
  overall: 'unknown',
  reasons: ['channels_not_checked'],
  checks: [
    { id: 'channels', status: 'not_checked', code: 'channels_not_checked', checkedAt: null, data: { configured: 1 } },
    { id: 'access', status: 'ok', code: 'passkey_required', checkedAt: null, data: { passkeys: 2 } },
    { id: 'vault', status: 'attention', code: 'vault_locked', checkedAt: null, data: {} },
    { id: 'provider', status: 'not_checked', code: 'provider_not_used_yet', checkedAt: null, data: {} },
  ],
}

function fakeLive() {
  let push!: (f: Frame) => void
  const fns: ((f: Frame) => void)[] = []
  push = (f) => fns.forEach((fn) => fn(f))
  const state = createStore<ConnState>({ s: 'live' })
  const live = { onFrame: (fn: (f: Frame) => void) => (fns.push(fn), () => {}), state } as unknown as LiveConnection
  return { live, push: (f: Frame) => push(f), state }
}

it('says "All systems ready" only when every check that applies is ok', () => {
  expect(healthLook({ overall: 'ok', attention: 0, reasons: [] })).toEqual({ text: 'All systems ready', tone: 'ok' })
  expect(healthLook({ overall: 'unknown', attention: 0, reasons: ['channels_not_checked'] })).toEqual({ text: 'Health unknown: channels not checked', tone: 'neutral' })
  expect(healthLook({ overall: 'unknown', attention: 0, reasons: ['provider_not_used_yet', 'channels_not_checked'] })).toEqual({ text: 'Health unknown', tone: 'warn' })
  expect(healthLook({ overall: 'attention', attention: 1, reasons: ['vault_locked'] })).toEqual({ text: 'Vault is locked', tone: 'bad' })
  expect(healthLook({ overall: 'attention', attention: 1, reasons: ['no_passkeys'] }).text).toBe('1 thing needs attention')
  expect(healthLook({ overall: 'attention', attention: 2, reasons: ['vault_locked', 'scheduler_not_running'] }).text).toBe('2 things need attention')
})

it('reads the summary once per connection and follows health frames; a locked vault never stays ready', async () => {
  const fake = createFakePorts()
  let reads = 0
  fake.ports.http = async (): Promise<HttpResponse> => (reads++, { status: 200, body: { ...checks, overall: 'ok', reasons: [] } })
  const l = fakeLive()
  const s = createHealthSummary(fake.ports, l.live)
  s.follow()
  expect(s.get()).toBeNull()
  l.push({ type: 'hello', serverStartedAt: 't', bootId: null })
  await tick()
  expect(s.get()).toMatchObject({ overall: 'ok' })
  l.push({ type: 'health', overall: 'attention', attention: 1, reasons: ['vault_locked'] })
  expect(healthLook(s.get()!).text).toBe('Vault is locked')
  expect(reads).toBe(1)
})

it('a read that started before a frame cannot undo it', async () => {
  const fake = createFakePorts()
  let release!: (r: HttpResponse) => void
  fake.ports.http = () => new Promise((r) => { release = r })
  const l = fakeLive()
  const s = createHealthSummary(fake.ports, l.live)
  s.follow()
  l.push({ type: 'hello', serverStartedAt: 't', bootId: null })
  l.push({ type: 'health', overall: 'attention', attention: 1, reasons: ['vault_locked'] })
  release({ status: 200, body: { ...checks, overall: 'ok', reasons: [] } })
  await tick()
  expect(s.get()?.overall).toBe('attention')
})

it('the page reads the checks once, then once more per burst of health frames', async () => {
  const fake = createFakePorts()
  let reads = 0
  fake.ports.http = async (): Promise<HttpResponse> => (reads++, { status: 200, body: checks })
  const l = fakeLive()
  const page = createHealthChecks(fake.ports, l.live)
  page.follow()
  await tick()
  expect(reads).toBe(1)
  for (let i = 0; i < 4; i++) l.push({ type: 'health', overall: 'unknown', attention: 0, reasons: [] })
  await tick()
  await tick()
  expect(reads).toBe(3)
})

it('access control being off reads as a setting, Off, never as working', () => {
  const [row] = checkRows({ ...checks, checks: [{ id: 'access', status: 'ok', code: 'access_open', checkedAt: null, data: {} }] }, () => '')
  expect(row).toMatchObject({ label: 'Access', fact: 'Off', title: 'Access control is off', detail: 'Anyone who can reach this address can use Seal.' })
  expect(checkRows(checks, () => '')[0]!.fact).toBeNull()
})

it('words each check from its code; a check that was not run never reads as working', () => {
  const rows = checkRows(checks, () => '14:03')
  expect(rows.map((r) => r.label)).toEqual(['Access', 'Vault', 'Provider', 'Channels'])
  expect(rows[0]).toMatchObject({ status: 'ok', detail: 'This page is protected. 2 passkeys are registered.' })
  expect(rows[1]).toMatchObject({ status: 'attention', title: 'Vault is locked' })
  expect(rows[2]).toMatchObject({ status: 'not_checked', title: 'Not checked' })
  expect(rows[3]).toMatchObject({ status: 'not_checked', title: 'Not checked' })
  const provider = (status: 'ok' | 'failed', code: string) =>
    checkRows({ ...checks, checks: [{ id: 'provider', status, code, checkedAt: '2026-11-30T13:58:00Z', data: {} }] }, () => 'today 13:58')[0]
  expect(provider('ok', 'provider_answered')!.detail).toBe('The provider answered the last request today 13:58.')
  expect(provider('failed', 'provider-error')).toMatchObject({ title: 'The last request failed', detail: "The provider's last answer today 13:58 was a failure. The session it happened in shows it." })
  expect(liveRow({ s: 'reconnecting', attempt: 1, nextTryAt: 0 })).toMatchObject({ status: 'attention', title: 'Reconnecting' })
})
