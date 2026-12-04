import type { Tone } from '../../core/settings/providers'
import { Check, Cross, Warn } from './icons'

const CLASS: Record<Tone, string> = { ok: 'pill pill-ok', warn: 'pill pill-warn', bad: 'pill pill-bad', plain: 'pill' }

/** A short state next to an item: the words carry the meaning, the colour only repeats it. */
export function StatePill({ text, tone, push }: { text: string; tone: Tone; push?: boolean }) {
  return (
    <span className={`${CLASS[tone]}${push ? ' push' : ''}`}>
      {tone === 'ok' ? <Check /> : tone === 'warn' ? <Warn /> : tone === 'bad' ? <Cross size={10} /> : null}
      {text}
    </span>
  )
}
