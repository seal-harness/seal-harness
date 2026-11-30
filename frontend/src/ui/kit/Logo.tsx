import dark from './logo-dark.svg'
import light from './logo-light.svg'

export function Logo({ theme }: { theme: 'light' | 'dark' }) {
  return <img src={theme === 'dark' ? dark : light} alt="" width={32} height={32} style={{ display: 'block' }} />
}
