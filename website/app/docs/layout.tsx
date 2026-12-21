import { DocsLayout } from 'fumadocs-ui/layouts/docs'
import type { Root, Node, Item } from 'fumadocs-core/page-tree'
import site from '../branding'
import pages from '../../generated/pages.json'

const labels: Record<string, string> = {
  user: 'Using ' + site.project, contributor: 'Contributing', adr: 'Architecture decisions',
}

function navigation(folder: string): Node[] {
  const files = pages.filter(p => p.file.startsWith(folder) && p.title !== 'Moved')
  const groups = new Set<string>()
  const entries: Item[] = []
  const index: Item[] = []
  for (const page of files) {
    const name = page.file.slice(folder.length)
    if (name.includes('/')) {
      groups.add(name.split('/')[0])
      continue
    }
    const item: Item = { type: 'page', url: page.url, name: page.label }
    if (name === 'README.md') index.push({ ...item, name: 'Overview' })
    else entries.push(item)
  }
  const folders = [...groups].sort((a, b) => Object.keys(labels).indexOf(a) - Object.keys(labels).indexOf(b))
  return [...index, ...entries, ...folders.map(key => ({
    type: 'folder' as const, name: labels[key] ?? key, defaultOpen: key === 'user',
    children: navigation(folder + key + '/'),
  }))]
}

const tree: Root = { name: site.project, children: navigation('docs/') }

export default function Layout({ children }: { children: React.ReactNode }) {
  return <DocsLayout tree={tree} githubUrl={site.repo}
    nav={{ title: <><img src={site.base + '/assets/icon.png'} alt="" width={30} height={30} /> {site.project}</> }}>
    {children}
  </DocsLayout>
}
