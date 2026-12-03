export type Ui = 'old' | 'new'

/**
 * Which app to start. `?ui=new` or `?ui=old` picks one and is remembered;
 * otherwise the remembered choice wins, and the old app is the default.
 */
export function chooseUi(search: string, stored: string | null): { ui: Ui; remember?: Ui } {
  const asked = new URLSearchParams(search).get('ui')
  if (asked === 'new' || asked === 'old') return { ui: asked, remember: asked }
  return { ui: stored === 'new' ? 'new' : 'old' }
}
