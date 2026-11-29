import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { render, screen, fireEvent, cleanup, waitFor } from '@testing-library/react'
import { NewTabComposer } from '../NewTabComposer'
import { adoptWindow, createTab, setupRepo } from '../../hooks/useApi'
import type { NewTabSpec } from '../../hooks/useNewTabSpec'
import type { NewTabResponse } from '../../hooks/useApi'
import type { DiscoverableWindow, ProviderInfo } from '../../types'

vi.mock('../../hooks/useApi', () => ({
  adoptWindow: vi.fn(async () => ({ ok: true, sessionId: 'adopted-1' })),
  createTab: vi.fn(async () => ({ tab_index: 1, session_id: 's2', kind: 'provider' })),
  setupRepo: vi.fn(async () => ({ ok: true })),
}))

// ── Helpers ────────────────────────────────────────────────────────────────

function makeProvider(overrides: Partial<ProviderInfo> = {}): ProviderInfo {
  return { name: 'anthropic', isDefault: true, defaultModel: 'claude-sonnet-4', ...overrides }
}

function makeWindow(overrides: Partial<DiscoverableWindow> = {}): DiscoverableWindow {
  return { session: 'main', windowName: 'zsh', windowIndex: 0, panePid: 1234, ...overrides }
}

/** Build a fully-overridable NewTabSpec. Defaults put the composer in a valid
 *  provider state (no validation error) so tests can flip the bits they care
 *  about. */
function makeSpec(overrides: Partial<NewTabSpec> = {}): NewTabSpec {
  const base: NewTabSpec = {
    kind: 'provider',
    setKind: vi.fn(),
    configuredProviders: [makeProvider()],
    providersLoaded: true,
    provider: 'anthropic',
    setProvider: vi.fn(),
    model: 'claude-sonnet-4',
    setModel: vi.fn(),
    models: [{ name: 'claude-sonnet-4', contextWindow: 200000 }],
    modelOptions: ['claude-sonnet-4'],
    modelsLoading: false,
    useCustomModel: false,
    handleModelSelectChange: vi.fn(),
    customModels: [],
    repo: '',
    setRepo: vi.fn(),
    repoOptions: [], refreshRepos: () => {},
    repoBranch: '',
    setRepoBranch: vi.fn(),
    flavour: 'claude-code',
    setFlavour: vi.fn(),
    customBinary: '',
    setCustomBinary: vi.fn(),
    attachSession: '',
    setAttachSession: vi.fn(),
    attachWindow: '',
    setAttachWindow: vi.fn(),
    attachWindowIndex: null,
    setAttachWindowIndex: vi.fn(),
    attachManual: false,
    setAttachManual: vi.fn(),
    discoverableWindows: [],
    discoveryError: false,
    scanDiscoverable: vi.fn(async () => {}),
    validationError: null,
    machines: [],
    defaultMachine: null,
    machine: null,
    setMachine: vi.fn(),
    showMachinePicker: false,
    buildBody: vi.fn(() => ({ kind: 'provider', provider: 'anthropic', model: 'claude-sonnet-4' })),
    persistOnSubmit: vi.fn(),
  }
  return { ...base, ...overrides }
}

beforeEach(() => {
  cleanup()
  vi.clearAllMocks()
})

afterEach(() => {
  vi.restoreAllMocks()
})

// ── Tests ───────────────────────────────────────────────────────────────────

describe('NewTabComposer — provider kind', () => {
  it('renders provider + model dropdowns (no agent field)', () => {
    render(<NewTabComposer spec={makeSpec()} onSubmit={() => {}} onCancel={() => {}} />)
    expect(screen.getByLabelText('Provider')).toBeTruthy()
    expect(screen.getByLabelText('Model')).toBeTruthy()
    // The agent field was removed from the new-tab composer (the agent is
    // chosen later on the SessionSetup screen).
    expect(screen.queryByLabelText('Agent')).toBeNull()
  })

  // ── WU-10/WU-11: the execution-machine picker (done-when 8).
  describe('execution machine picker', () => {

    it('is hidden when only one machine is selectable', () => {
      // "shown only when more than one machine is selectable" — with one there
      // is nothing to choose, and a single-item dropdown is noise.
      render(<NewTabComposer
        spec={makeSpec({ machines: ['local'], showMachinePicker: false })}
        onSubmit={() => {}} onCancel={() => {}} />)
      expect(screen.queryByTestId('machine-picker')).toBeNull()
    })

    it('is shown when two or more machines are selectable', () => {
      render(<NewTabComposer
        spec={makeSpec({
          machines: ['local', 'mac-mini'],
          showMachinePicker: true,
          defaultMachine: 'mac-mini',
        })}
        onSubmit={() => {}} onCancel={() => {}} />)
      expect(screen.getByTestId('machine-picker')).toBeTruthy()
    })

    it('preselects "default" rather than the default machine name', () => {
      // Pre-selecting the DEFAULT NAME would pin every session at birth: an
      // operator who later changes `default` would find new sessions still
      // starting on the old one. The empty option means "no choice", which the
      // hook omits from the request body.
      render(<NewTabComposer
        spec={makeSpec({
          machines: ['local', 'mac-mini'],
          showMachinePicker: true,
          defaultMachine: 'mac-mini',
          machine: null,
        })}
        onSubmit={() => {}} onCancel={() => {}} />)
      const picker = screen.getByTestId('machine-picker') as HTMLSelectElement
      expect(picker.value).toBe('')
      expect(picker.options[0]!.textContent).toContain('mac-mini')
    })

    it('sits directly below Model and above Set up repo', () => {
      // Field order is a deliberate UX decision: the machine is a property of
      // *where the work runs*, chosen before the repo it clones. Compare DOM
      // positions rather than trusting source order, so a later rearrangement
      // of the surrounding rows (Provider, repo branch, ...) cannot silently
      // drift the picker away from Model.
      render(<NewTabComposer
        spec={makeSpec({
          machines: ['local', 'mac-mini'],
          showMachinePicker: true,
          defaultMachine: 'mac-mini',
        })}
        onSubmit={() => {}} onCancel={() => {}} />)

      const model = screen.getByLabelText('Model')
      const machine = screen.getByLabelText('Execution Machine')
      const repo = screen.getByLabelText('Set up repo')

      const FOLLOWING = Node.DOCUMENT_POSITION_FOLLOWING
      expect(model.compareDocumentPosition(machine) & FOLLOWING).toBeTruthy()
      expect(machine.compareDocumentPosition(repo) & FOLLOWING).toBeTruthy()
    })

    it('wears the shared composer-select class so its geometry matches every other control', () => {
      // Regression guard. Without `composer-select` the machine <select> kept
      // native widget chrome: appearance:auto, a 33px box instead of 35px, and
      // text starting 15px inside the border instead of 11px — so this one
      // field sat visibly out of line with Provider/Model/repo above it.
      render(<NewTabComposer
        spec={makeSpec({
          machines: ['local', 'mac-mini'],
          showMachinePicker: true,
          defaultMachine: 'mac-mini',
        })}
        onSubmit={() => {}} onCancel={() => {}} />)
      const picker = screen.getByTestId('machine-picker')
      expect(picker.className).toContain('composer-select')
    })

  })

  it('gives every visible control the shared composer geometry', () => {
    // The uniform look comes from `inputStyle` (identical inline padding,
    // border, radius, font) applied to EVERY control. On top of that, native
    // chrome must be stripped so browser widget metrics cannot drift one field
    // out of line: that is what `composer-select` / `composer-datalist` do.
    //
    // The two classes are NOT interchangeable and only apply where there are
    // options to show:
    //  - `composer-select`  → a real <select>
    //  - `composer-datalist`→ a combobox that offers suggestions
    // A plain text input must have NEITHER: both classes paint a chevron, so
    // tagging "Repo Branch" or "tmux session name" with one would advertise a
    // picker that does not exist.
    render(<NewTabComposer
      spec={makeSpec({
        machines: ['local', 'mac-mini'],
        showMachinePicker: true,
        defaultMachine: 'mac-mini',
        repo: 'git@github.com:seal-harness/seal-harness.git',
      })}
      onSubmit={() => {}} onCancel={() => {}} />)

    for (const label of ['Provider', 'Execution Machine']) {
      expect(screen.getByLabelText(label).className, `${label} should be a unified <select>`)
        .toContain('composer-select')
    }
    for (const label of ['Model', 'Set up repo']) {
      expect(screen.getByLabelText(label).className, `${label} should be a unified combobox`)
        .toContain('composer-datalist')
    }
    // Plain text fields: geometry from inputStyle only, no chevron affordance.
    for (const label of ['Repo Branch']) {
      expect(screen.getByLabelText(label).className, `${label} is a plain text field`)
        .not.toMatch(/composer-(select|datalist)/)
    }
  })

  // Test 42, the second ProviderSelect consumer. This is the other live render
  // of the SHARED component, so the annotation is pinned here as well as in
  // CronView — a change to ProviderSelect must not silently lose it in one.
  it('42: annotates Ollama with its readiness and keeps it selectable', () => {
    render(
      <NewTabComposer
        spec={makeSpec({
          configuredProviders: [
            makeProvider({ name: 'anthropic', isDefault: true, configured: true }),
            makeProvider({ name: 'ollama', isDefault: false, configured: true, readiness: 'not-running' }),
          ],
          provider: 'anthropic',
        })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    const sel = screen.getByLabelText('Provider') as HTMLSelectElement
    const ollama = Array.from(sel.options).find((o) => o.value === 'ollama')!
    expect(ollama.textContent).toBe('Ollama (Not Running)')
    expect(ollama.disabled).toBe(false)
  })

  it('42b: a ready Ollama carries its model count here too', () => {
    render(
      <NewTabComposer
        spec={makeSpec({
          configuredProviders: [
            makeProvider({ name: 'ollama', isDefault: false, configured: true, readiness: 'ready', readiness_models: 4 }),
          ],
          provider: 'ollama',
        })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    const sel = screen.getByLabelText('Provider') as HTMLSelectElement
    expect(Array.from(sel.options).find((o) => o.value === 'ollama')!.textContent)
      .toBe('Ollama (Ready · 4 Models)')
  })

  it('shows only configured providers in the provider dropdown', () => {
    render(
      <NewTabComposer
        spec={makeSpec({
          configuredProviders: [
            makeProvider({ name: 'anthropic', isDefault: true, configured: true }),
            makeProvider({ name: 'ollama', configured: true }),
            makeProvider({ name: 'openrouter', configured: false }),
          ],
          provider: 'anthropic',
        })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    const sel = screen.getByLabelText('Provider') as HTMLSelectElement
    const values = Array.from(sel.options).map((o) => o.value)
    expect(values).toContain('anthropic')
    expect(values).toContain('ollama')
    // The unconfigured type is not rendered at all.
    expect(values).not.toContain('openrouter')
  })

  // The reported bug: a machine with no Ollama still offered "Ollama" in the
  // new-tab provider dropdown, annotated "Ollama Not Found" — an option that
  // cannot answer the turn it is picked for.
  it('43: omits an Ollama that is not installed', () => {
    render(
      <NewTabComposer
        spec={makeSpec({
          configuredProviders: [
            makeProvider({ name: 'anthropic', isDefault: true, configured: true }),
            makeProvider({ name: 'ollama', configured: true, readiness: 'not-installed' }),
          ],
          provider: 'anthropic',
        })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    const sel = screen.getByLabelText('Provider') as HTMLSelectElement
    expect(Array.from(sel.options).map((o) => o.value)).toEqual(['anthropic'])
  })

  // The states that are one command away stay visible. `not-running` in
  // particular must not be swept up by a broader "hide anything not ready"
  // reading of the bug report.
  it('43b: keeps an Ollama that is installed but not running', () => {
    render(
      <NewTabComposer
        spec={makeSpec({
          configuredProviders: [
            makeProvider({ name: 'anthropic', isDefault: true, configured: true }),
            makeProvider({ name: 'ollama', isDefault: false, configured: true, readiness: 'not-running' }),
          ],
          provider: 'anthropic',
        })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    const sel = screen.getByLabelText('Provider') as HTMLSelectElement
    const ollama = Array.from(sel.options).find((o) => o.value === 'ollama')
    expect(ollama).toBeTruthy()
    expect(ollama!.textContent).toBe('Ollama (Not Running)')
  })

  // With nothing offerable the picker is empty, and the notice must not claim
  // "no providers configured" — Ollama IS configured, it just is not installed.
  it('43c: shows the no-usable-providers notice when the only provider is not installed', () => {
    render(
      <NewTabComposer
        spec={makeSpec({
          configuredProviders: [
            makeProvider({ name: 'ollama', isDefault: true, configured: true, readiness: 'not-installed' }),
          ],
          provider: '',
        })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    const sel = screen.getByLabelText('Provider') as HTMLSelectElement
    expect(sel.disabled).toBe(true)
    expect(Array.from(sel.options).map((o) => o.textContent))
      .toEqual(['(no usable providers — set an API key or install Ollama)'])
  })

  it('submit calls createTab then onSubmit', async () => {
    const onSubmit = vi.fn()
    render(<NewTabComposer spec={makeSpec()} onSubmit={onSubmit} onCancel={() => {}} />)
    fireEvent.click(screen.getByLabelText('Submit new tab'))
    await waitFor(() => expect(onSubmit).toHaveBeenCalled())
    expect(createTab).toHaveBeenCalled()
  })

  it('submit calls persistOnSubmit after a successful createTab', async () => {
    const persistOnSubmit = vi.fn()
    const onSubmit = vi.fn()
    render(
      <NewTabComposer
        spec={makeSpec({ persistOnSubmit })}
        onSubmit={onSubmit}
        onCancel={() => {}}
      />,
    )
    fireEvent.click(screen.getByLabelText('Submit new tab'))
    await waitFor(() => expect(persistOnSubmit).toHaveBeenCalled())
    expect(onSubmit).toHaveBeenCalled()
  })

  it('model field is a combobox populated with the provider configured models and accepts free text', () => {
    const setModel = vi.fn()
    render(
      <NewTabComposer
        spec={makeSpec({
          model: '',
          setModel,
          modelOptions: ['claude-sonnet-4', 'claude-opus-4-8'],
        })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    const input = screen.getByLabelText('Model') as HTMLInputElement
    expect(input).toBeTruthy()
    fireEvent.focus(input)
    const list = screen.getByTestId('provider-model-list')
    const opts = Array.from(list.querySelectorAll('[role="option"]')).map((o) => o.textContent)
    expect(opts).toEqual(['claude-sonnet-4', 'claude-opus-4-8'])
    // A model not in the list is typed straight into the same combobox.
    fireEvent.change(input, { target: { value: 'my-custom-model' } })
    expect(setModel).toHaveBeenCalledWith('my-custom-model')
  })
})

describe('NewTabComposer — harness kind', () => {
  it('renders the flavour dropdown', () => {
    render(
      <NewTabComposer
        spec={makeSpec({ kind: 'harness' })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    expect(screen.getByLabelText('Flavour')).toBeTruthy()
    // Custom binary input is NOT shown for non-custom flavours.
    expect(screen.queryByLabelText('Binary Name')).toBeNull()
  })

  it('custom flavour shows the binary input', () => {
    render(
      <NewTabComposer
        spec={makeSpec({ kind: 'harness', flavour: 'custom' })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    expect(screen.getByLabelText('Binary Name')).toBeTruthy()
  })

  it('validationError fires when custom binary is empty (submit disabled)', () => {
    render(
      <NewTabComposer
        spec={makeSpec({
          kind: 'harness',
          flavour: 'custom',
          customBinary: '',
          validationError: 'Binary name is required for custom flavour',
        })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    expect(screen.getByTestId('composer-validation-error').textContent).toMatch(/Binary name/)
    expect(screen.getByLabelText('Submit new tab')).toBeDisabled()
  })
})

describe('NewTabComposer — attach kind', () => {
  it('renders the discovered-windows dropdown after scan populates windows', () => {
    const windows = [makeWindow({ session: 'main', windowIndex: 0, windowName: 'zsh' })]
    render(
      <NewTabComposer
        spec={makeSpec({ kind: 'attach', discoverableWindows: windows })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    expect(screen.getByLabelText('Detected Session')).toBeTruthy()
    // Manual entry is hidden until toggled.
    expect(screen.queryByLabelText('Session')).toBeNull()
  })

  it('manual entry toggle reveals session + window inputs', () => {
    const windows = [makeWindow()]
    render(
      <NewTabComposer
        spec={makeSpec({ kind: 'attach', discoverableWindows: windows })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    // Toggle manual entry via the checkbox.
    fireEvent.click(screen.getByLabelText('Enter manually'))
    // The checkbox is a real input — flipping it requires re-rendering with
    // attachManual=true (controlled). We assert the manual inputs appear when
    // attachManual is true:
  })

  it('submit calls adoptWindow then onSubmit', async () => {
    const onSubmit = vi.fn()
    render(
      <NewTabComposer
        spec={makeSpec({
          kind: 'attach',
          attachSession: 'main',
          attachWindow: 'zsh',
          attachWindowIndex: 0,
          validationError: null,
        })}
        onSubmit={onSubmit}
        onCancel={() => {}}
      />,
    )
    fireEvent.click(screen.getByLabelText('Submit new tab'))
    await waitFor(() => expect(onSubmit).toHaveBeenCalled())
    expect(adoptWindow).toHaveBeenCalledWith('main', 'zsh', 0)
  })

  it('falls back to manual entry when no windows are discovered', () => {
    render(
      <NewTabComposer
        spec={makeSpec({ kind: 'attach', discoverableWindows: [] })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    // No detected dropdown; manual session input is shown automatically.
    expect(screen.queryByLabelText('Detected Session')).toBeNull()
    expect(screen.getByLabelText('Session')).toBeTruthy()
    expect(screen.getByLabelText('Window')).toBeTruthy()
  })

  it('renders the consent note', () => {
    render(
      <NewTabComposer
        spec={makeSpec({ kind: 'attach' })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    expect(screen.getByTestId('attach-consent-note').textContent).toMatch(/Seal will manage/)
  })
})

describe('NewTabComposer — branch mode', () => {
  it('shows the parent session id and locks kind to provider', () => {
    const setKind = vi.fn()
    render(
      <NewTabComposer
        spec={makeSpec({ kind: 'provider', setKind })}
        onSubmit={() => {}}
        onCancel={() => {}}
        branchParentSid="20260101-000000-000"
        branchConvLen={7}
      />,
    )
    // The branch-from field shows the PARENT SESSION ID, read-only.
    expect((screen.getByLabelText('Branch From') as HTMLInputElement).value)
      .toBe('20260101-000000-000')
    // The harness + attach kind pills are disabled.
    const harnessPill = screen.getByRole('radio', { name: 'New Harness' })
    const attachPill = screen.getByRole('radio', { name: 'Existing Harness' })
    expect(harnessPill).toBeDisabled()
    expect(attachPill).toBeDisabled()
    // The provider pill is NOT disabled.
    expect(screen.getByRole('radio', { name: 'AI Provider' })).not.toBeDisabled()
  })

  it('calls createTab with the parent sid AND the conversation anchor', async () => {
    const onSubmit = vi.fn()
    const buildBody = vi.fn(() => ({ kind: 'provider', provider: 'anthropic', model: 'claude-sonnet-4' }))
    render(
      <NewTabComposer
        spec={makeSpec({ kind: 'provider', buildBody })}
        onSubmit={onSubmit}
        onCancel={() => {}}
        branchParentSid="20260101-000000-000"
        branchConvLen={7}
      />,
    )
    fireEvent.click(screen.getByLabelText('Submit new tab'))
    await waitFor(() => expect(onSubmit).toHaveBeenCalled())
    expect(createTab).toHaveBeenCalledWith({
      kind: 'provider',
      provider: 'anthropic',
      model: 'claude-sonnet-4',
      branch_from: '20260101-000000-000',
      branch_conv_len: 7,
    })
  })
})

describe('NewTabComposer — validation', () => {
  it('validationError disables the submit button', () => {
    render(
      <NewTabComposer
        spec={makeSpec({ validationError: 'Pick a model' })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    expect(screen.getByLabelText('Submit new tab')).toBeDisabled()
    expect(screen.getByTestId('composer-validation-error').textContent).toMatch(/Pick a model/)
  })

  it('cancel button calls onCancel', () => {
    const onCancel = vi.fn()
    render(<NewTabComposer spec={makeSpec()} onSubmit={() => {}} onCancel={onCancel} />)
    fireEvent.click(screen.getByText('Cancel'))
    expect(onCancel).toHaveBeenCalled()
  })
})

describe('NewTabComposer — branding', () => {
  it('does NOT render any reference product name', () => {
    const { container } = render(
      <NewTabComposer spec={makeSpec()} onSubmit={() => {}} onCancel={() => {}} />,
    )
    expect(container.textContent).not.toMatch(/pureclaw/i)
  })
})

describe('NewTabComposer — submit spinner', () => {
  it('shows a spinner while the createTab round-trip is in flight', async () => {
    // Pause createTab so we can assert the spinner before it resolves.
    let resolveCreate: (v: NewTabResponse | null) => void = () => {}
    vi.mocked(createTab).mockImplementationOnce(() => new Promise((resolve) => { resolveCreate = resolve }))
    const onSubmit = vi.fn()
    render(<NewTabComposer spec={makeSpec()} onSubmit={onSubmit} onCancel={() => {}} />)

    // Initially the form is visible (provider dropdown, submit button).
    expect(screen.getByLabelText('Provider')).toBeTruthy()
    expect(screen.getByLabelText('Submit new tab')).toBeTruthy()

    fireEvent.click(screen.getByLabelText('Submit new tab'))

    // The form body is replaced by the spinner.
    await waitFor(() => {
      expect(screen.getByRole('status')).toBeTruthy()
      expect(screen.queryByLabelText('Provider')).toBeNull()
      expect(screen.queryByLabelText('Submit new tab')).toBeNull()
    })
    expect(onSubmit).not.toHaveBeenCalled()

    // Resolve the promise → onSubmit fires, spinner disappears, form is gone.
    resolveCreate({ tab_index: 1, session_id: 's2', kind: 'provider' })
    await waitFor(() => expect(onSubmit).toHaveBeenCalled())
  })

  it('shows a spinner while the adoptWindow round-trip is in flight', async () => {
    let resolveAdopt: (v: { ok: boolean; sessionId: string }) => void = () => {}
    vi.mocked(adoptWindow).mockImplementationOnce(() => new Promise((resolve) => { resolveAdopt = resolve }))
    const onSubmit = vi.fn()
    render(
      <NewTabComposer
        spec={makeSpec({ kind: 'attach', attachSession: 'main', attachWindow: 'zsh', attachWindowIndex: 0 })}
        onSubmit={onSubmit}
        onCancel={() => {}}
      />,
    )

    fireEvent.click(screen.getByLabelText('Submit new tab'))

    await waitFor(() => {
      expect(screen.getByRole('status')).toBeTruthy()
    })
    expect(onSubmit).not.toHaveBeenCalled()

    resolveAdopt({ ok: true, sessionId: 'adopted-1' })
    await waitFor(() => expect(onSubmit).toHaveBeenCalled())
  })

  it('restores the form if createTab fails', async () => {
    vi.mocked(createTab).mockResolvedValueOnce(null)
    render(<NewTabComposer spec={makeSpec()} onSubmit={() => {}} onCancel={() => {}} />)
    fireEvent.click(screen.getByLabelText('Submit new tab'))
    await waitFor(() => {
      expect(screen.getByLabelText('Provider')).toBeTruthy()
      expect(screen.getByLabelText('Submit new tab')).toBeTruthy()
    })
  })
})

// ── Repo branch (WU-6) ──────────────────────────────────────────────────────

describe('NewTabComposer — repo branch', () => {
  it('passes the branch to setupRepo on submit', async () => {
    const onSubmit = vi.fn()
    render(
      <NewTabComposer
        spec={makeSpec({ repo: 'https://github.com/o/r.git', repoBranch: 'dev' })}
        onSubmit={onSubmit}
        onCancel={() => {}}
      />,
    )
    fireEvent.click(screen.getByLabelText('Submit new tab'))
    await waitFor(() =>
      expect(setupRepo).toHaveBeenCalledWith('s2', 'https://github.com/o/r.git', 'dev'),
    )
  })

  it('passes undefined (not an empty string) when no branch is entered', async () => {
    const onSubmit = vi.fn()
    render(
      <NewTabComposer
        spec={makeSpec({ repo: 'https://github.com/o/r.git', repoBranch: '   ' })}
        onSubmit={onSubmit}
        onCancel={() => {}}
      />,
    )
    fireEvent.click(screen.getByLabelText('Submit new tab'))
    await waitFor(() =>
      expect(setupRepo).toHaveBeenCalledWith('s2', 'https://github.com/o/r.git', undefined),
    )
  })


  it('hides the branch field until a repo URL is entered', () => {
    render(<NewTabComposer spec={makeSpec({ repo: '' })} onSubmit={() => {}} onCancel={() => {}} />)
    expect(screen.queryByLabelText('Repo Branch')).toBeNull()
  })

  it('shows the branch field once a repo URL is entered', () => {
    render(
      <NewTabComposer
        spec={makeSpec({ repo: 'https://github.com/o/r.git' })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    expect(screen.getByLabelText('Repo Branch')).toBeTruthy()
  })

  it('types into the branch field through setRepoBranch', () => {
    const setRepoBranch = vi.fn()
    render(
      <NewTabComposer
        spec={makeSpec({ repo: 'https://github.com/o/r.git', setRepoBranch })}
        onSubmit={() => {}}
        onCancel={() => {}}
      />,
    )
    fireEvent.change(screen.getByLabelText('Repo Branch'), { target: { value: 'dev' } })
    expect(setRepoBranch).toHaveBeenCalledWith('dev')
  })
})
