import { fireEvent, render, screen } from '@testing-library/react'
import type { GrabbedFrame } from '../../core/capture/screenshot'
import type { Rect } from '../../core/capture/region'
import { RegionSelect } from './RegionSelect'

function frame(w = 800, h = 600): GrabbedFrame {
  return {
    image: new Blob(['x'], { type: 'image/png' }),
    width: w,
    height: h,
    crop: async () => new Blob([]),
    release: () => {},
  }
}

/** jsdom returns all-zero rects; give the image its own box so the drag can be translated. */
function stubImageBox(left: number, top: number, width: number, height: number) {
  const orig = HTMLElement.prototype.getBoundingClientRect
  HTMLElement.prototype.getBoundingClientRect = function () {
    if (this.classList?.contains('bug-region-frame')) {
      return { left, top, width, height, right: left + width, bottom: top + height, x: left, y: top, toJSON: () => ({}) } as DOMRect
    }
    return orig.call(this)
  }
  return () => { HTMLElement.prototype.getBoundingClientRect = orig }
}

it('names itself with the instruction line, and takes focus on Cancel when the frame freezes', () => {
  const restore = stubImageBox(0, 0, 400, 300)
  try {
    render(<RegionSelect frame={frame()} url="blob:x" onSelect={() => {}} onCancel={() => {}} />)
    expect(screen.getByRole('dialog', { name: 'Drag a rectangle. Escape cancels.' })).toBeInTheDocument()
    const cancel = screen.getByRole('button', { name: 'Cancel' })
    expect(document.activeElement).toBe(cancel)
    expect(cancel.closest('.bug-region-card')).not.toBe(null)
  } finally { restore() }
})

it('maps a drag in the image box to frame pixels and hands the rectangle over', () => {
  const restore = stubImageBox(40, 25, 400, 300) // half-scale box, offset by (40,25)
  const seen: Rect[] = []
  try {
    render(<RegionSelect frame={frame(800, 600)} url="blob:x" onSelect={(r) => seen.push(r)} onCancel={() => {}} />)
    const layer = document.querySelector('.bug-overlay')!
    fireEvent.pointerDown(layer, { button: 0, clientX: 140, clientY: 125, pointerId: 1 })
    fireEvent.pointerMove(layer, { clientX: 240, clientY: 225, pointerId: 1 })
    fireEvent.pointerUp(layer, { clientX: 240, clientY: 225, pointerId: 1 })
    // Local drag was (100,100)→(200,200) in a 400×300 box of an 800×600 frame: ×2.
    expect(seen).toEqual([{ x: 200, y: 200, width: 200, height: 200 }])
  } finally { restore() }
})

it('a press that never moved cancels and hands nothing over', () => {
  const restore = stubImageBox(0, 0, 400, 300)
  let cancelled = 0
  const seen: Rect[] = []
  try {
    render(<RegionSelect frame={frame()} url="blob:x" onSelect={(r) => seen.push(r)} onCancel={() => { cancelled++ }} />)
    const layer = document.querySelector('.bug-overlay')!
    fireEvent.pointerDown(layer, { button: 0, clientX: 10, clientY: 10, pointerId: 1 })
    fireEvent.pointerUp(layer, { clientX: 10, clientY: 10, pointerId: 1 })
    expect(seen).toEqual([])
    expect(cancelled).toBe(1)
  } finally { restore() }
})

it('Escape cancels from the window, before any pointer event', () => {
  const restore = stubImageBox(0, 0, 400, 300)
  let cancelled = 0
  try {
    render(<RegionSelect frame={frame()} url="blob:x" onSelect={() => {}} onCancel={() => { cancelled++ }} />)
    fireEvent.keyDown(window, { key: 'Escape' })
    expect(cancelled).toBe(1)
  } finally { restore() }
})

it('the Cancel button cancels', () => {
  const restore = stubImageBox(0, 0, 400, 300)
  let cancelled = 0
  try {
    render(<RegionSelect frame={frame()} url="blob:x" onSelect={() => {}} onCancel={() => { cancelled++ }} />)
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }))
    expect(cancelled).toBe(1)
  } finally { restore() }
})

it('a press outside the image is ignored', () => {
  const restore = stubImageBox(100, 100, 200, 150)
  const seen: Rect[] = []
  let cancelled = 0
  try {
    render(<RegionSelect frame={frame()} url="blob:x" onSelect={(r) => seen.push(r)} onCancel={() => { cancelled++ }} />)
    const layer = document.querySelector('.bug-overlay')!
    fireEvent.pointerDown(layer, { button: 0, clientX: 10, clientY: 10, pointerId: 1 })
    fireEvent.pointerMove(layer, { clientX: 50, clientY: 50, pointerId: 1 })
    fireEvent.pointerUp(layer, { clientX: 50, clientY: 50, pointerId: 1 })
    expect(seen).toEqual([])
    expect(cancelled).toBe(0)
  } finally { restore() }
})

it('draws the live outline and the size readout in frame pixels while dragging', () => {
  const restore = stubImageBox(0, 0, 400, 300)
  try {
    render(<RegionSelect frame={frame(800, 600)} url="blob:x" onSelect={() => {}} onCancel={() => {}} />)
    const layer = document.querySelector('.bug-overlay')!
    fireEvent.pointerDown(layer, { button: 0, clientX: 0, clientY: 0, pointerId: 1 })
    fireEvent.pointerMove(layer, { clientX: 100, clientY: 50, pointerId: 1 })
    const sel = document.querySelector('.bug-select')!
    expect(sel).not.toBeNull()
    expect(screen.getByText('200 × 100 pixels')).toBeInTheDocument()
  } finally { restore() }
})

it('the layer is the crosshair overlay, a labelled dialog with the Cancel button outside the drag target', () => {
  const restore = stubImageBox(0, 0, 400, 300)
  try {
    render(<RegionSelect frame={frame()} url="blob:x" onSelect={() => {}} onCancel={() => {}} />)
    const layer = document.querySelector('.bug-overlay')!
    expect(layer.className).toContain('bug-overlay')
    expect(layer.getAttribute('role')).toBe('dialog')
    expect(layer.getAttribute('aria-modal')).toBe('true')
    const cancel = screen.getByRole('button', { name: 'Cancel' })
    expect(cancel.closest('.bug-region-card')).not.toBeNull()
    // The instruction card is a sibling of the stage, not inside the drag target's image box.
    expect(cancel.closest('.bug-region-stage')).toBeNull()
    expect(screen.getByAltText(/Frozen screen/)).toBeInTheDocument()
  } finally { restore() }
})
