import { useState } from 'react'
import { addModel } from '../../core/settings/providers'
import { Cross, Plus } from './icons'

/** The models someone uses often: remove one with its ×, add one by name. The same model is never listed twice. */
export function ModelTags({ models, onChange }: { models: string[]; onChange: (models: string[]) => void }) {
  const [typed, setTyped] = useState('')
  const add = () => { onChange(addModel(models, typed)); setTyped('') }
  const taken = models.includes(typed.trim())
  return (
    <div className="field">
      <span className="field-label" id="prModels">Models you use often</span>
      <div className="tags" role="group" aria-labelledby="prModels">
        {models.map((m) => (
          <span key={m} className="tag mono">{m}
            <button type="button" className="tag-x" aria-label={`Remove ${m}`} onClick={() => onChange(models.filter((x) => x !== m))}><Cross /></button>
          </span>
        ))}
        <input className="input mono" style={{ width: 200 }} type="text" aria-label="Model to add" autoComplete="off" spellCheck={false} value={typed}
          onChange={(e) => setTyped(e.target.value)} onKeyDown={(e) => { if (e.key === 'Enter') { e.preventDefault(); add() } }} />
        <button type="button" className="btn btn-sm" disabled={!typed.trim() || taken} onClick={add}><Plus />Add model</button>
      </div>
      <span className="hint">{taken ? 'This model is already in the list.' : 'These appear first when you choose a model.'}</span>
    </div>
  )
}
