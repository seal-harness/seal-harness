/**
 * The sizes the operator reported, measured rather than asserted by class name.
 *
 * Measured in a real browser because `seal.css` decides them: every size is
 * `.seal .btn { height: 44px }` (`seal.css:80`). Rendered outside a `.seal`
 * wrapper both boxes report `auto`, so `0 === 0` and the test would pass while
 * the defect shipped — which is exactly how `Use this model` stayed 32px beside
 * a 44px dropdown. Hence the wrapper, as `MessageRow.browser.test.tsx:32` does.
 *
 * `buttons.test.tsx` covers the class rule across every page and state; this
 * covers the two measurements that rule is there to protect.
 */
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render } from '@testing-library/react'
import type { ProviderCard } from '../../core/api/setup'
import { ConnectResult } from './ConnectResult'
import { RepositoryStep } from './RepositoryStep'
import { stubMatchMedia, withPorts } from './testing'
import '../../styles/fonts.css'
import '../../styles/seal.css'
import '../../styles/app.css'

beforeEach(stubMatchMedia)
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

/** Heights, measured against the stylesheet. The `.seal` class is what applies it. */
const box = (el: Element) => el.getBoundingClientRect()

const card: ProviderCard = {
  id: 'ollama-cloud', label: 'Ollama Cloud', configured: true, isDefault: true, default_model: 'gemma4:31b',
  requires_base_url: false, requires_name: false, readiness: null, readiness_models: null,
}

const noop = () => {}

it('Use this model is the same height as the model list beside it', () => {
  const { container } = render(
    <div className="seal-app seal seal-light">
      <ConnectResult label="Ollama Cloud" card={card} name="ollama-cloud" onToVault={noop} onTestAgain={noop}
        onChooseModel={async () => true}
        state={{ phase: 'connected', saved: true, models: 2, verified: true, latencyMs: 9, modelNames: ['gemma4:31b', 'qwen3-coder:480b'] }} />
    </div>,
    { wrapper: withPorts },
  )
  // "Use this model" only appears once a *different* model is picked.
  const pick = container.querySelector('select#connect-model')!
  expect(pick).toBeTruthy()
  fireEvent.change(pick, { target: { value: 'qwen3-coder:480b' } })
  const use = [...container.querySelectorAll('button')].find((b) => b.textContent === 'Use this model')!
  expect(use).toBeTruthy()
  expect(box(use).height).toBe(box(pick).height)
  // Both measured against the stylesheet, so a missing `.seal` wrapper (which
  // would make both `auto`, i.e. 0 here) cannot pass as equality.
  expect(box(use).height).toBe(44)
})

it('a button in the wizard is exactly as tall as a text field', () => {
  const { container } = render(
    <div className="seal-app seal seal-light">
      <RepositoryStep rail={[]}
        step={{ id: 'repository', required: false, status: 'pending', code: 'no_repository', detail: 'x', actions: ['configure'] }}
        state={{ phase: 'idle' }} onAdd={noop} onCheck={noop} onReplace={noop} onNext={noop} onSkip={noop} onAddAnother={noop} />
    </div>,
    { wrapper: withPorts },
  )
  const input = container.querySelector('.onb-main .input')!
  const primary = [...container.querySelectorAll('.onb-foot button')].find((b) => b.textContent === 'Add repository')!
  expect(input).toBeTruthy()
  expect(primary).toBeTruthy()
  expect(box(primary).height).toBe(box(input).height)
  // The reference height itself, so a stylesheet change to both is not a silent pass.
  expect(box(primary).height).toBe(44)
})

it('the label changing does not change the height, nor move a neighbour out of its row', () => {
  // Done-when 2's surviving half: `.btn` has no width (seal.css:80), so a longer
  // label widens the button. What must not happen is a height change or a wrap.
  // The buttons' absolute `y` shifts when the busy card enters the body, so the
  // comparison is *relative*: every foot button stays on the same line as its
  // sibling, which is what a wrap would break.
  const { container, rerender } = render(
    <div className="seal-app seal seal-light">
      <RepositoryStep rail={[]}
        step={{ id: 'repository', required: false, status: 'pending', code: 'no_repository', detail: 'x', actions: ['configure'] }}
        state={{ phase: 'idle' }} onAdd={noop} onCheck={noop} onReplace={noop} onNext={noop} onSkip={noop} onAddAnother={noop} />
    </div>,
    { wrapper: withPorts },
  )
  const foot = () => [...container.querySelectorAll('.onb-foot button')]
  /** Each button's height, and its top relative to the first one: 0 means same line. */
  const shape = () => {
    const list = foot().map((b) => ({ h: box(b).height, top: box(b).top }))
    const first = list[0]?.top ?? 0
    return list.map((b) => ({ h: b.h, line: Math.round(b.top - first) }))
  }
  const before = shape()
  // Absolute, so a page rendered without the stylesheet (every height `auto`)
  // cannot satisfy "unchanged" by being zero throughout.
  expect(before.map((b) => b.h)).toEqual(before.map(() => 44))
  // Same page, a busy label: "Adding…" is shorter than "Add repository".
  rerender(
    <div className="seal-app seal seal-light">
      <RepositoryStep rail={[]}
        step={{ id: 'repository', required: false, status: 'pending', code: 'no_repository', detail: 'x', actions: ['configure'] }}
        state={{ phase: 'adding' }} onAdd={noop} onCheck={noop} onReplace={noop} onNext={noop} onSkip={noop} onAddAnother={noop} />
    </div>,
  )
  const after = shape()
  expect(after.length).toBe(before.length)
  // A zero height would make "unchanged" true for a missing stylesheet.
  for (const b of before) expect(b.h).toBe(44)
  for (let i = 0; i < before.length; i++) {
    expect(after[i]!.h).toBe(before[i]!.h)
    // A wrap would push a button onto a second line.
    expect(after[i]!.line).toBe(before[i]!.line)
  }
})
