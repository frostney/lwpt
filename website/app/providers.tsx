'use client'

import { useStaticSearch } from 'fumadocs-core/search/client'
import { RootProvider } from 'fumadocs-ui/provider/next'
import { SearchDialog, SearchDialogClose, SearchDialogContent, SearchDialogHeader,
  SearchDialogIcon, SearchDialogInput, SearchDialogList, SearchDialogOverlay,
  type SearchDialogProps } from 'fumadocs-ui/components/dialog/search'

function Search(props: Pick<SearchDialogProps, 'open' | 'onOpenChange'>) {
  const search = useStaticSearch({ from: '/lwpt/assets/search.json' })
  return <SearchDialog {...props} {...search}>
    <SearchDialogOverlay />
    <SearchDialogContent>
      <SearchDialogHeader>
        <SearchDialogIcon /><SearchDialogInput /><SearchDialogClose />
      </SearchDialogHeader>
      <SearchDialogList />
    </SearchDialogContent>
  </SearchDialog>
}

export default function Providers({ children }: { children: React.ReactNode }) {
  return <RootProvider search={{ SearchDialog: Search }}>{children}</RootProvider>
}
