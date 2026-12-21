import { describe, expect, it } from 'vitest'
import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import { getSetup, setLocalExecution } from './setup'

function serve(body: unknown) {
  const fake = createFakePorts()
  const seen: HttpRequest[] = []
  fake.ports.http = (req) => {
    seen.push(req)
    return Promise.resolve({ status: 200, body } as HttpResponse)
  }
  return { ports: fake.ports, seen }
}

const oldPayload = {
  required_complete: false,
  steps: [],
  providers: [],
}

const newPayload = {
  ...oldPayload,
  machine_count: 2,
  reached_machines: 1,
  machines_unreadable: true,
  local_execution_recorded: true,
  allow_localhost: false,
  hardened_build: true,
}

describe('getSetup', () => {
  it('decodes the six local/machine facts', async () => {
    const { ports } = serve(newPayload)
    const r = await getSetup(ports)
    expect(r).toMatchObject({
      ok: true,
      value: {
        machine_count: 2, reached_machines: 1, machines_unreadable: true,
        local_execution_recorded: true, allow_localhost: false, hardened_build: true,
      },
    })
  })

  // An older gateway sends none of the six: the wizard must still read them,
  // as an install with no machines and no recorded choice (default: local on).
  it('reads an older payload as an install with no machines and no record', async () => {
    const { ports } = serve(oldPayload)
    const r = await getSetup(ports)
    expect(r).toMatchObject({
      ok: true,
      value: {
        machine_count: 0, reached_machines: 0, machines_unreadable: false,
        local_execution_recorded: false, allow_localhost: true, hardened_build: false,
      },
    })
  })
})

describe('setLocalExecution', () => {
  it('POSTs the answer to /api/setup/local-execution', async () => {
    const { ports, seen } = serve({
      allow_localhost: false, local_execution_recorded: true, default_machine: 'builder',
    })
    const r = await setLocalExecution(ports, false)
    expect(seen.map((q) => `${q.method} ${q.path}`)).toEqual(['POST /api/setup/local-execution'])
    expect(seen[0]!.body).toEqual({ allow_localhost: false })
    expect(r).toEqual({
      ok: true,
      value: { allow_localhost: false, local_execution_recorded: true, default_machine: 'builder' },
    })
  })

  it('carries default_error when the choice was recorded but no default was named', async () => {
    const { ports } = serve({
      allow_localhost: false, local_execution_recorded: true, default_machine: null, default_error: true,
    })
    const r = await setLocalExecution(ports, false)
    expect(r).toMatchObject({ ok: true, value: { default_machine: null, default_error: true } })
  })
})
