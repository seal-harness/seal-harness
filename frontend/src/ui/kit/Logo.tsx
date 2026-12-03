import dark from './logo-dark.svg'
import light from './logo-light.svg'

export function Logo({ theme, size = 32 }: { theme: 'light' | 'dark'; size?: number }) {
  return <img src={theme === 'dark' ? dark : light} alt="" width={size} height={size} style={{ display: 'block' }} />
}
