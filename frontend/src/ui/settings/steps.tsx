import { createContext, useContext, useEffect, useRef, useState, type MouseEvent, type ReactNode } from 'react'
import { useLayout } from '../shell/layout'
import { ChevronLeft } from './icons'

type Step = 'list' | 'editor'

const StepsContext = createContext<{ label: string; back(): void } | null>(null)

/**
 * The list and the editor of one area. Under 800 px they are two steps: opening
 * an item or starting a new one shows the editor, and its back button the list.
 * Both stay mounted, so what was typed in the editor survives the list step.
 */
export function TwoSteps({ label, children }: { label: string; children: ReactNode }) {
  const { slim } = useLayout()
  const [step, setStep] = useState<Step>('list')
  const box = useRef<HTMLDivElement>(null)
  const moved = useRef(false)
  const go = (next: Step) => {
    moved.current = true
    setStep(next)
  }
  // After a step change: the new step starts at the top, and focus goes where the step begins.
  useEffect(() => {
    if (!moved.current) return
    moved.current = false
    const el = box.current
    if (!el) return
    el.closest('.seal')?.scrollTo?.(0, 0)
    const target = step === 'editor'
      ? el.querySelector<HTMLElement>('[data-back-to-list]')
      : el.querySelector<HTMLElement>('.list .lrow.is-active') ?? el.querySelector<HTMLElement>('.list button')
    target?.focus()
  }, [step])
  // Every button in the list opens something in the editor: a row, or a "new" form.
  const onClick = (e: MouseEvent<HTMLDivElement>) => {
    if (slim && step === 'list' && e.target instanceof Element && e.target.closest('.list button')) go('editor')
  }
  return (
    <StepsContext.Provider value={{ label, back: () => go('list') }}>
      <div ref={box} className={`steps is-${step}`} onClick={onClick}>{children}</div>
    </StepsContext.Provider>
  )
}

/** In the editor step of a narrow window: back to the list. Nothing in a wide window. */
export function BackToList() {
  const steps = useContext(StepsContext)
  const { slim } = useLayout()
  if (!steps || !slim) return null
  return (
    <button type="button" className="btn btn-sm btn-quiet" data-back-to-list="" onClick={steps.back}>
      <ChevronLeft />{steps.label}
    </button>
  )
}

/** A head holding only the back button, for editor states that have no head of their own. */
export function BackHead() {
  const steps = useContext(StepsContext)
  const { slim } = useLayout()
  if (!steps || !slim) return null
  return <div className="page-head"><BackToList /></div>
}
