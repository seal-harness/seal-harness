import { Cross } from '../settings/icons'

/** A field's problem, shown under it and named by the field's aria-describedby. */
export function FieldError({ id, text }: { id: string; text: string }) {
  return <span className="field-error" id={id}><Cross />{text}</span>
}
