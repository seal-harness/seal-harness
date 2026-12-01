import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest'
import { renderHook, act, waitFor } from '@testing-library/react'
import { useNewTabSpec } from '../useNewTabSpec'

// useNewTabSpec now imports streamClient for the machines-changed WS
// subscription. Mock it with no-op handlers for all methods the hook uses.
const unsub = () => {}
vi.mock('../../lib/streamClient', () => ({
  streamClient: () => ({
    onMachinesChanged: () => unsub,
    onReposChanged: () => unsub,
  }),
}))

// The persisted UI state to return from GET /api/ui/state. Tests can override
// via `setUiStateResponse`.
let uiStateResponse: unknown = { last_options: null, custom_models: [], repo_history: [] }

beforeEach(() => {
  uiStateResponse = { last_options: null, custom_models: [], repo_history: [] }
  vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
    if (url === '/api/agents') return new Response(JSON.stringify([{ name: 'dev', isDefault: true }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
    if (url === '/api/providers') return new Response(JSON.stringify([{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4' }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
    if (url === '/api/providers/anthropic/models') return new Response(JSON.stringify([{ name: 'claude-sonnet-4', contextWindow: 200000 }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
    if (url === '/api/harnesses/discover') return new Response(JSON.stringify([]), { status: 200, headers: { 'Content-Type': 'application/json' } })
    if (url === '/api/repos') return new Response(JSON.stringify([]), { status: 200, headers: { 'Content-Type': 'application/json' } })
    if (url === '/api/ui/state' && (!init || init.method === 'GET')) return new Response(JSON.stringify(uiStateResponse), { status: 200, headers: { 'Content-Type': 'application/json' } })
    if (url === '/api/ui/state' && init?.method === 'PUT') return new Response('{"ok":true}', { status: 200, headers: { 'Content-Type': 'application/json' } })
    if (url === '/api/ui/custom-models' && init?.method === 'POST') return new Response('{"ok":true}', { status: 200, headers: { 'Content-Type': 'application/json' } })
    if (url === '/api/ui/repos' && init?.method === 'POST') return new Response('{"ok":true}', { status: 200, headers: { 'Content-Type': 'application/json' } })
    return new Response('{}', { status: 200, headers: { 'Content-Type': 'application/json' } })
  }))
})

afterEach(() => {
  vi.unstubAllGlobals()
})

describe('useNewTabSpec', () => {
  it('defaults to kind=provider and auto-loads providers + models', async () => {
    const { result } = renderHook(() => useNewTabSpec())
    expect(result.current.kind).toBe('provider')
    await waitFor(() => expect(result.current.providersLoaded).toBe(true))
    await waitFor(() => expect(result.current.models.length).toBeGreaterThan(0))
    expect(result.current.provider).toBe('anthropic')
    expect(result.current.model).toBe('claude-sonnet-4')
    expect(result.current.validationError).toBeNull()
  })

  it('modelOptions prefers the configured models over the static list', async () => {
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url === '/api/providers') {
        return new Response(JSON.stringify([{
          name: 'anthropic',
          isDefault: true,
          defaultModel: 'claude-opus-4-8',
          models: ['claude-opus-4-8', 'claude-sonnet-4'],
        }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      if (url === '/api/providers/anthropic/models') {
        return new Response(JSON.stringify([{ name: 'static-model', contextWindow: 1 }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      if (url === '/api/ui/state') {
        return new Response(JSON.stringify({ last_options: null, custom_models: [], repo_history: [] }), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
    }))
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.modelOptions).toEqual(['claude-opus-4-8', 'claude-sonnet-4']))
    expect(result.current.model).toBe('claude-opus-4-8')
  })

  it('buildBody produces the flat CreateTabBody for kind=provider', async () => {
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.model).toBe('claude-sonnet-4'))
    const body = result.current.buildBody()
    expect(body).toEqual({ kind: 'provider', provider: 'anthropic', model: 'claude-sonnet-4' })
  })

  it('buildBody produces {kind:"harness", harness_id:flavour} for kind=harness', async () => {
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.providersLoaded).toBe(true))
    act(() => result.current.setKind('harness'))
    const body = result.current.buildBody()
    expect(body.kind).toBe('harness')
    expect(body.harness_id).toBe('claude-code')
  })

  it('buildBody encodes custom binary as custom:<binary> for kind=harness', async () => {
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.providersLoaded).toBe(true))
    act(() => {
      result.current.setKind('harness')
      result.current.setFlavour('custom')
      result.current.setCustomBinary('my-tool')
    })
    const body = result.current.buildBody()
    expect(body.harness_id).toBe('custom:my-tool')
  })

  it('validationError fires for custom flavour with no binary', async () => {
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.providersLoaded).toBe(true))
    act(() => {
      result.current.setKind('harness')
      result.current.setFlavour('custom')
    })
    expect(result.current.validationError).toBe('Binary name is required for custom flavour')
  })

  it('validationError fires for attach with no session', async () => {
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.providersLoaded).toBe(true))
    act(() => result.current.setKind('attach'))
    expect(result.current.validationError).toBe('Pick or enter a session to attach to')
  })

  it('loads customModels from the persisted UI state', async () => {
    uiStateResponse = { last_options: null, custom_models: ['claude-3-opus', 'gpt-4o'], repo_history: [] }
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.customModels).toEqual(['claude-3-opus', 'gpt-4o']))
  })

  it('loads repoOptions from the persisted UI state', async () => {
    uiStateResponse = { last_options: null, custom_models: [], repo_history: ['https://github.com/foo/bar', 'git@host:x/y'] }
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.repoOptions).toEqual(['https://github.com/foo/bar', 'git@host:x/y']))
  })

  it('restores the last-entered repo URL from last_options.repo', async () => {
    uiStateResponse = {
      last_options: { kind: 'provider', provider: 'anthropic', model: 'claude-sonnet-4', useCustomModel: false, flavour: 'claude-code', customBinary: '', attachSession: '', attachWindow: '', attachManual: false, repo: 'https://github.com/foo/bar' },
      custom_models: [],
      repo_history: [],
    }
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.repo).toBe('https://github.com/foo/bar'))
  })

  it('persistOnSubmit PUTs last_options and records the custom model', async () => {
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.model).toBe('claude-sonnet-4'))
    act(() => {
      result.current.handleModelSelectChange('__custom__')
      result.current.setModel('claude-3-opus-20240229')
    })
    act(() => result.current.persistOnSubmit())
    await waitFor(() => {
      const calls = (fetch as unknown as ReturnType<typeof vi.fn>).mock.calls
      const put = calls.find(([u, init]) => u === '/api/ui/state' && init?.method === 'PUT')
      const add = calls.find(([u, init]) => u === '/api/ui/custom-models' && init?.method === 'POST')
      expect(put).toBeTruthy()
      expect(add).toBeTruthy()
      if (put) {
        const body = JSON.parse((put[1]!.body as string))
        expect(body.model).toBe('claude-3-opus-20240229')
        expect(body.useCustomModel).toBe(true)
      }
      if (add) {
        const body = JSON.parse((add[1]!.body as string))
        expect(body.model).toBe('claude-3-opus-20240229')
      }
    })
    // The custom-model list is updated optimistically.
    expect(result.current.customModels).toContain('claude-3-opus-20240229')
  })

  it('persistOnSubmit records the repo URL to history when one is entered', async () => {
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.model).toBe('claude-sonnet-4'))
    act(() => result.current.setRepo('https://github.com/foo/bar'))
    act(() => result.current.persistOnSubmit())
    await waitFor(() => {
      const calls = (fetch as unknown as ReturnType<typeof vi.fn>).mock.calls
      const addRepo = calls.find(([u, init]) => u === '/api/ui/repos' && init?.method === 'POST')
      expect(addRepo).toBeTruthy()
      if (addRepo) {
        const body = JSON.parse((addRepo[1]!.body as string))
        expect(body.url).toBe('https://github.com/foo/bar')
      }
    })
    // The repo history is updated optimistically.
    expect(result.current.repoOptions).toContain('https://github.com/foo/bar')
  })

  it('keeps repoBranch in memory and NEVER persists it', async () => {
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.model).toBe('claude-sonnet-4'))
    act(() => result.current.setRepo('https://github.com/foo/bar'))
    act(() => result.current.setRepoBranch('dev-branch'))
    expect(result.current.repoBranch).toBe('dev-branch')
    act(() => result.current.persistOnSubmit())
    await waitFor(() => {
      const calls = (fetch as unknown as ReturnType<typeof vi.fn>).mock.calls
      const put = calls.find(([u, init]) => u === '/api/ui/state' && init?.method === 'PUT')
      expect(put).toBeTruthy()
      if (put) {
        const body = put[1]!.body as string
        // A branch is repo-specific: the last-used one is not recalled.
        expect(body).not.toContain('dev-branch')
        expect(body).not.toContain('branch')
      }
    })
  })

  // A provider the picker refuses to offer must not be auto-selected either:
  // the form would then submit a session bound to a provider that cannot
  // answer, with the choice invisible in the dropdown.
  it('never auto-selects an Ollama that is not installed', async () => {
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url === '/api/providers') {
        return new Response(JSON.stringify([
          // The default is the unavailable one; a usable provider exists.
          { name: 'ollama', isDefault: true, configured: true, readiness: 'not-installed' },
          { name: 'anthropic', configured: true, defaultModel: 'claude-sonnet-4' },
        ]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      if (url === '/api/ui/state') {
        return new Response(JSON.stringify({ last_options: null, custom_models: [], repo_history: [] }), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
    }))
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.providersLoaded).toBe(true))
    await waitFor(() => expect(result.current.provider).toBe('anthropic'))
  })

  // With nothing usable, the provider stays empty rather than naming the
  // unavailable one, and validation explains why Submit is disabled.
  it('reports a validation error when the only configured provider is not installed', async () => {
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url === '/api/providers') {
        return new Response(JSON.stringify([
          { name: 'ollama', isDefault: true, configured: true, readiness: 'not-installed' },
        ]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      if (url === '/api/ui/state') {
        return new Response(JSON.stringify({ last_options: null, custom_models: [], repo_history: [] }), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
    }))
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.providersLoaded).toBe(true))
    await waitFor(() => expect(result.current.validationError).not.toBeNull())
    expect(result.current.validationError).toContain('No usable provider')
  })

  // A remembered provider that has since been uninstalled is replaced, not
  // submitted: the same rule as the auto-default above, from the restore path.
  it('does not restore a last-used provider that is not installed', async () => {
    uiStateResponse = {
      last_options: { kind: 'provider', provider: 'ollama', model: 'llama3.2', useCustomModel: false, flavour: 'claude-code', customBinary: '', attachSession: '', attachWindow: '', attachManual: false, repo: '' },
      custom_models: [],
      repo_history: [],
    }
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url === '/api/providers') {
        return new Response(JSON.stringify([
          { name: 'ollama', isDefault: true, configured: true, readiness: 'not-installed' },
          { name: 'anthropic', configured: true, defaultModel: 'claude-sonnet-4' },
        ]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      if (url === '/api/ui/state') {
        return new Response(JSON.stringify(uiStateResponse), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
    }))
    const { result } = renderHook(() => useNewTabSpec())
    await waitFor(() => expect(result.current.providersLoaded).toBe(true))
    await waitFor(() => expect(result.current.provider).toBe('anthropic'))
  })

  // The GET /api/machines response shape changed from {selectable: string[], default}
  // to {machines: [{name, selectable, ...}], default}. The picker adapter must
  // extract selectable names from the machines array, not the old top-level
  // selectable field.
  it('extracts selectable machine names from the new {machines: [...]} response shape', async () => {
    vi.stubGlobal('fetch', vi.fn(async (url: string) => {
      if (url === '/api/machines') {
        return new Response(JSON.stringify({
          machines: [
            { name: 'linux-builder', host: 'h', user: 'u', port: 22, workspace: '/w', is_default: true, is_local: false, selectable: true, reason: null, summary: 'h · u' },
            { name: 'bad-host', host: '10.0.0.1', user: 'u', port: 22, workspace: null, is_default: false, is_local: false, selectable: false, reason: 'missing workspace', summary: '10.0.0.1 · u' },
            { name: 'local', host: null, user: null, port: null, workspace: null, is_default: false, is_local: true, selectable: true, reason: null, summary: 'this machine' },
          ],
          default: 'linux-builder',
        }), { status: 200, headers: { 'Content-Type': 'application/json' } })
      }
      if (url === '/api/providers') return new Response(JSON.stringify([{ name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4' }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/providers/anthropic/models') return new Response(JSON.stringify([{ name: 'claude-sonnet-4', contextWindow: 200000 }]), { status: 200, headers: { 'Content-Type': 'application/json' } })
      if (url === '/api/ui/state') return new Response(JSON.stringify({ last_options: null, custom_models: [], repo_history: [] }), { status: 200, headers: { 'Content-Type': 'application/json' } })
      return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } })
    }))
    const { result } = renderHook(() => useNewTabSpec())
    // Wait for the machines fetch to resolve. Only the two selectable machines
    // (linux-builder and local) should appear — bad-host is not selectable.
    await waitFor(() => expect(result.current.machines).toEqual(['linux-builder', 'local']))
    expect(result.current.defaultMachine).toBe('linux-builder')
    // With 2 selectable machines, the picker is shown.
    expect(result.current.showMachinePicker).toBe(true)
  })
})
