import Link from 'next/link'
import site from './branding'

export default function NotFound() {
  return <main className="m-auto max-w-xl px-6 py-32">
    <img src={site.base + '/assets/icon.png'} width={48} height={48} alt={site.project} />
    <h1 className="my-6 text-4xl font-bold tracking-tight">Page not found</h1>
    <p>This link may have moved. Try searching the <Link className="underline" href="/docs/">documentation</Link> or return to the <Link className="underline" href="/">home page</Link>.</p>
  </main>
}
