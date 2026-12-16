import type { Metadata } from 'next'
import Providers from './providers'
import './style.css'

export const metadata: Metadata = {
  title: { default: 'LWPT · Lightweight Pascal toolkit', template: '%s · LWPT' },
  description: 'Build, test and manage dependencies for FreePascal and Delphi projects with one command-line tool.',
  metadataBase: new URL('https://frostney.github.io'),
  icons: { icon: '/lwpt/assets/icon.png' },
  openGraph: { images: [{ url: '/lwpt/assets/social.png', width: 1200, height: 630, alt: 'LWPT · Lightweight Pascal toolkit' }] },
}

export default function Layout({ children }: { children: React.ReactNode }) {
  return <html lang="en" suppressHydrationWarning>
    <body className="flex min-h-screen flex-col">
      <Providers>{children}</Providers>
    </body>
  </html>
}
