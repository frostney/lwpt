import { notFound } from 'next/navigation'
import { DocsPage, DocsBody } from 'fumadocs-ui/layouts/docs/page'
import pages from '../../../generated/pages.json'

type Props = { params: Promise<{ slug?: string[] }> }

function getPage(slug: string[] = []) {
  const url = '/' + ['docs', ...slug.map(encodeURIComponent)].join('/') + '/'
  return pages.find(p => p.url === url) ?? notFound()
}

export function generateStaticParams() {
  return pages.map(p => ({ slug: p.url.split('/').slice(2, -1).map(decodeURIComponent) }))
}

export async function generateMetadata({ params }: Props) {
  return { title: getPage((await params).slug).title }
}

export default async function Page({ params }: Props) {
  const page = getPage((await params).slug)
  return <DocsPage toc={page.toc}>
    <DocsBody>
      <div className="markdown" dangerouslySetInnerHTML={{ __html: page.html }} />
    </DocsBody>
    {page.file !== 'docs/adr/README.md' &&
      <a className="text-sm text-fd-muted-foreground underline" href={'https://github.com/frostney/lwpt/blob/main/' + page.file}>
        Read the Markdown on GitHub
      </a>}
  </DocsPage>
}
