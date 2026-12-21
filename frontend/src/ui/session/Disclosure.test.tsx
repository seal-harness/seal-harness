import { fireEvent, render, screen } from '@testing-library/react'
import { useState } from 'react'
import { Disclosure } from './Disclosure'

const button = () => screen.getByRole('button')

describe('a part that opens', () => {
  it('keeps its own state when nothing outside tells it what to do', () => {
    render(<Disclosure label="Thinking"><p>body</p></Disclosure>)
    expect(button().getAttribute('aria-expanded')).toBe('false')
    expect(screen.queryByText('body')).toBeNull()
    fireEvent.click(button())
    expect(button().getAttribute('aria-expanded')).toBe('true')
    expect(screen.getByText('body')).toBeTruthy()
  })

  it('is fully controlled when given both an open state and a toggle: no state of its own', () => {
    const onToggle = vi.fn()
    const { rerender } = render(<Disclosure label="Thinking" open={false} onToggle={onToggle}><p>body</p></Disclosure>)
    expect(button().getAttribute('aria-expanded')).toBe('false')
    fireEvent.click(button())
    // It asks; it does not decide. The state it renders is still the one it was given.
    expect(onToggle).toHaveBeenCalledWith(true)
    expect(button().getAttribute('aria-expanded')).toBe('false')
    rerender(<Disclosure label="Thinking" open onToggle={onToggle}><p>body</p></Disclosure>)
    expect(button().getAttribute('aria-expanded')).toBe('true')
    expect(screen.getByText('body')).toBeTruthy()
    fireEvent.click(button())
    expect(onToggle).toHaveBeenLastCalledWith(false)
  })

  it('closes when the outside says close, which the old latch could not do', () => {
    // The defect this replaces: `Disclosure` only ever opened, so a level going from 3 to 1
    // would never have closed anything.
    const { rerender } = render(<Disclosure label="Thinking" open onToggle={() => {}}><p>body</p></Disclosure>)
    expect(screen.getByText('body')).toBeTruthy()
    rerender(<Disclosure label="Thinking" open={false} onToggle={() => {}}><p>body</p></Disclosure>)
    expect(screen.queryByText('body')).toBeNull()
  })

  it('reacts to both edges of an open flag when it is given no toggle', () => {
    const { rerender } = render(<Disclosure label="Thinking" open={false}><p>body</p></Disclosure>)
    expect(screen.queryByText('body')).toBeNull()
    rerender(<Disclosure label="Thinking" open><p>body</p></Disclosure>)
    expect(screen.getByText('body')).toBeTruthy()
    rerender(<Disclosure label="Thinking" open={false}><p>body</p></Disclosure>)
    expect(screen.queryByText('body')).toBeNull()
  })

  it('works driven by a parent that owns the state, as the product uses it', () => {
    // The parent is the one that decides; a click only asks it. A level change is the parent
    // replacing its own state, which is what `Transcript`/`SessionPage` will do.
    function Parent() {
      const [open, setOpen] = useState(false)
      return (
        <>
          <button type="button" onClick={() => setOpen(false)}>level</button>
          <Disclosure label="Thinking" open={open} onToggle={setOpen}><p>body</p></Disclosure>
        </>
      )
    }
    render(<Parent />)
    expect(screen.queryByText('body')).toBeNull()
    fireEvent.click(screen.getByRole('button', { name: /Thinking/ }))
    expect(screen.getByText('body')).toBeTruthy()
    // The outside decision wins back: the part closes.
    fireEvent.click(screen.getByRole('button', { name: 'level' }))
    expect(screen.queryByText('body')).toBeNull()
  })
})
