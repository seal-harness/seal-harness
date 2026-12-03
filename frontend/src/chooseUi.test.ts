import { chooseUi } from './chooseUi'

describe('chooseUi', () => {
  it('starts the old app by default', () => {
    expect(chooseUi('', null)).toEqual({ ui: 'old' })
  })

  it('opens and remembers the app named in the address', () => {
    expect(chooseUi('?ui=new', null)).toEqual({ ui: 'new', remember: 'new' })
    expect(chooseUi('?ui=old', 'new')).toEqual({ ui: 'old', remember: 'old' })
  })

  it('uses the remembered choice and ignores unknown values', () => {
    expect(chooseUi('', 'new')).toEqual({ ui: 'new' })
    expect(chooseUi('?ui=other', 'new')).toEqual({ ui: 'new' })
    expect(chooseUi('', 'garbage')).toEqual({ ui: 'old' })
  })
})
