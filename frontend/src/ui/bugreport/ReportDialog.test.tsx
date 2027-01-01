import { act, fireEvent, render, screen } from '@testing-library/react'
import { vi } from 'vitest'
import type { Artifact, CaptureFacts } from '../../core/bugreport/facts'
import { ReportDialog } from './ReportDialog'

const facts: CaptureFacts = {
  page: '/sessions/abc',
  at: Date.UTC(2026, 11, 7, 14, 2, 33),
  browser: 'TestAgent/1.0',
  window: { width: 1440, height: 900, dpr: 2, screenWidth: 1728, screenHeight: 1117 },
}
const build = { version: '0.9.2', commit: 'a1b2c3d', system: 'linux-x86_64' }
const png: Artifact = { kind: 'image', bytes: new Blob(['x'], { type: 'image/png' }), type: 'image/png', width: 1240, height: 480 }

function setup(opts: { artifact?: Artifact | null; pendingBuild?: boolean; build?: typeof build | null } = {}) {
  const copied: string[] = []
  Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText: async (t: string) => { copied.push(t) } } })
  let discarded = 0
  let closed = 0
  const saves: string[] = []
  let saveFails = false
  const view = () => (
    <ReportDialog
      facts={facts}
      artifact={opts.artifact === undefined ? png : opts.artifact}
      build={opts.pendingBuild ? undefined : opts.build === undefined ? build : opts.build}
      onSave={() => { if (saveFails) return null; saves.push('seal-screenshot-x.png'); return 'seal-screenshot-x.png' }}
      onDiscard={() => { discarded++ }}
      onClose={() => { closed++ }}
    />
  )
  const v = render(view())
  return { copied, saves, discarded: () => discarded, closed: () => closed, v, failSave: () => { saveFails = true } }
}

it('shows the artifact, the rows, the text box and the three actions, with focus on Copy report', async () => {
  const { v } = setup()
  expect(screen.getByRole('heading', { name: 'Bug report' })).toBeInTheDocument()
  expect(screen.getByAltText(/Bug report screenshot/)).toBeInTheDocument()
  expect(screen.getByText('1240 × 480 pixels · 1 B')).toBeInTheDocument()
  expect(screen.getByLabelText('Report')).toBeInTheDocument()
  expect(screen.getByLabelText('What went wrong')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Discard' })).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Save' })).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Copy report' })).toBeInTheDocument()
  await act(async () => { void v })
  expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Copy report' }))
})

it('copies exactly the rows shown, and says Copied then Copy again', async () => {
  const { copied } = setup()
  fireEvent.click(screen.getByRole('button', { name: 'Copy report' }))
  await act(async () => { await Promise.resolve() })
  expect(copied[0]).toContain('Seal version: 0.9.2 (a1b2c3d), linux-x86_64')
  expect(copied[0]).toContain('Page: /sessions/abc')
  expect(copied[0]).not.toContain('Save downloads this as a file')
  expect(await screen.findByRole('button', { name: 'Copy again' })).toBeInTheDocument()
  expect(screen.getByText(/Copied/)).toBeInTheDocument()
})

it('a Seal version row that settles after a copy appears only on Copy again', async () => {
  const { copied, v } = setup({ pendingBuild: true })
  expect(screen.queryByText('Seal version')).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Copy report' }))
  await act(async () => { await Promise.resolve() })
  expect(copied[0]).not.toContain('Seal version')
  // The read settles: the shown rows stay frozen until the next Copy.
  v.rerender(<ReportDialog facts={facts} artifact={png} build={build} onSave={() => 'x'} onDiscard={() => {}} onClose={() => {}} />)
  expect(screen.queryByText('Seal version')).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Copy again' }))
  await act(async () => { await Promise.resolve() })
  expect(copied[1]).toContain('Seal version')
})

it('Save keeps the dialog open and Copy still works afterwards; Close replaces Discard', async () => {
  const { saves, closed, discarded } = setup()
  fireEvent.click(screen.getByRole('button', { name: 'Save' }))
  expect(saves).toEqual(['seal-screenshot-x.png'])
  expect(screen.getByText('Saved to Downloads')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Copy report' })).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Close' })).toBeInTheDocument()
  expect(screen.queryByRole('button', { name: 'Discard' })).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Close' }))
  expect(closed()).toBe(1)
  expect(discarded()).toBe(0)
})

it('a throwing writer shows a footer status and keeps the dialog open', () => {
  const { failSave } = setup()
  failSave()
  fireEvent.click(screen.getByRole('button', { name: 'Save' }))
  expect(screen.getByText('The file could not be saved.')).toBeInTheDocument()
  expect(screen.queryByRole('button', { name: 'Close' })).toBeNull()
})

it('the empty capture says Nothing was captured, has no Save and no Copy, and focuses Discard', async () => {
  const { v } = setup({ artifact: null })
  expect(screen.getByText('Nothing was captured.')).toBeInTheDocument()
  expect(screen.queryByRole('button', { name: 'Save' })).toBeNull()
  expect(screen.queryByRole('button', { name: 'Copy report' })).toBeNull()
  await act(async () => { void v })
  expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Discard' }))
})

it('Discard and Escape call onDiscard', () => {
  const { discarded, v } = setup()
  fireEvent.click(screen.getByRole('button', { name: 'Discard' }))
  expect(discarded()).toBe(1)
  fireEvent.keyDown(v.container.querySelector('.bug-report')!, { key: 'Escape' })
  expect(discarded()).toBe(2)
})

it('the refused clipboard shows the text selected, never "Copied"', async () => {
  Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText: async () => { throw new Error('denied') } } })
  render(<ReportDialog facts={facts} artifact={png} build={build} onSave={() => 'x'} onDiscard={() => {}} onClose={() => {}} />)
  fireEvent.click(screen.getByRole('button', { name: 'Copy report' }))
  await act(async () => { await Promise.resolve() })
  expect(await screen.findByText(/didn't allow copying/)).toBeInTheDocument()
  expect((screen.getByLabelText('Report text') as HTMLTextAreaElement).value).toContain('Page: /sessions/abc')
})

it('re-reads the What went wrong box on every Copy, and the copied text carries it', async () => {
  const { copied } = setup()
  fireEvent.change(screen.getByLabelText('What went wrong'), { target: { value: 'the panel jitters' } })
  fireEvent.click(screen.getByRole('button', { name: 'Copy report' }))
  await act(async () => { await Promise.resolve() })
  expect(copied[0]).toContain('the panel jitters')
  fireEvent.change(screen.getByLabelText('What went wrong'), { target: { value: 'and the row jumps' } })
  fireEvent.click(screen.getByRole('button', { name: 'Copy again' }))
  await act(async () => { await Promise.resolve() })
  expect(copied[1]).toContain('and the row jumps')
  expect(copied[1]).not.toContain('the panel jitters')
})

it('revokes the object URL it made when the dialog closes', () => {
  const create = vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:made')
  const revoke = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {})
  try {
    const v = render(<ReportDialog facts={facts} artifact={png} build={build} onSave={() => 'x'} onDiscard={() => {}} onClose={() => {}} />)
    expect(create).toHaveBeenCalled()
    v.unmount()
    expect(revoke).toHaveBeenCalledWith('blob:made')
  } finally {
    create.mockRestore()
    revoke.mockRestore()
  }
})
