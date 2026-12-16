import type { Metadata } from 'next'
import Providers from './providers'
import site, { title, images } from './branding'
import './style.css'

export const metadata: Metadata = {
  title: { default: title, template: '%s · ' + site.project },
  description: 'Build, test and manage dependencies for FreePascal and Delphi projects with one command-line tool.',
  metadataBase: new URL(site.origin),
  icons: { icon: site.base + '/assets/icon.png' },
  openGraph: { images },
}

export default function Layout({ children }: { children: React.ReactNode }) {
  return <html lang="en" suppressHydrationWarning>
    <body className="flex min-h-screen flex-col">
      <Providers>{children}</Providers>
    </body>
  </html>
}
