import { useState } from 'react'
import { addModel, typedModels } from '../../core/settings/providers'
import { Cross, Plus } from './icons'

/**
 * The models someone uses often: remove one with its ×, add one by name. The
 * field suggests the models the provider listed; any other name can be typed,
 * and several at once (commas or new lines) are added each on its own. The
 * same model is never listed twice.
 */
export function ModelTags({ models, listed = [], onChange }: { models: string[]; listed?: readonly string[]; onChange: (models: string[]) => void }) {
  const [typed, setTyped] = useState('')
  const [empty, setEmpty] = useState(false)
  const add = () => {
    if (!typed.trim()) { setEmpty(true); return }
    onChange(addModel(models, typed)); setTyped('')
  }
  const names = typedModels(typed)
  const taken = names.length > 0 && names.every((m) => models.includes(m))
  const offered = listed.filter((m) => !models.includes(m))
  return (
    <div className="field">
      <span className="field-label" id="prModels">Models you use often</span>
      <div className="tags" role="group" aria-labelledby="prModels">
        {models.map((m) => (
          <span key={m} className="tag mono">{m}
            <button type="button" className="tag-x" aria-label={`Remove ${m}`} onClick={() => onChange(models.filter((x) => x !== m))}><Cross /></button>
          </span>
        ))}
        <input className="input mono" style={{ width: 220 }} type="text" aria-label="Model to add" autoComplete="off" spellCheck={false} value={typed}
          placeholder={offered.length > 0 ? 'Pick or type a model' : 'Model name'} list={offered.length > 0 ? 'prListedModels' : undefined}
          onChange={(e) => { setTyped(e.target.value); setEmpty(false) }}
          onPaste={(e) => {
            // A one-line field drops pasted line breaks, which would join two names into one.
            const text = e.clipboardData.getData('text')
            if (!/[\r\n]/.test(text)) return
            e.preventDefault(); setTyped(`${typed}${typed.trim() ? ', ' : ''}${typedModels(text).join(', ')}`); setEmpty(false)
          }} onKeyDown={(e) => { if (e.key === 'Enter') { e.preventDefault(); add() } }} />
        {offered.length > 0 ? <datalist id="prListedModels">{offered.map((m) => <option key={m} value={m} />)}</datalist> : null}
        <button type="button" className="btn btn-sm" disabled={taken} onClick={add}><Plus />Add model</button>
      </div>
      <span className="hint">
        {taken ? (names.length === 1 ? 'This model is already in the list.' : 'These models are already in the list.')
          : empty ? 'Type a model name in the field first, or pick one from its list.'
          : offered.length > 0 ? `The field lists ${offered.length} more ${offered.length === 1 ? 'model' : 'models'} from the provider. These appear first when you choose a model.`
          : 'These appear first when you choose a model. Separate several names with commas.'}
      </span>
    </div>
  )
}
