'use client'

import { useState } from 'react'
import site from './branding'
import { optionSearch } from './option-search'
import { useStaticSearch } from 'fumadocs-core/search/client'
import { RootProvider } from 'fumadocs-ui/provider/next'
import { SearchDialog, SearchDialogClose, SearchDialogContent, SearchDialogHeader,
  SearchDialogIcon, SearchDialogInput, SearchDialogList, SearchDialogOverlay,
  type SearchDialogProps } from 'fumadocs-ui/components/dialog/search'

function Search(props: Pick<SearchDialogProps, 'open' | 'onOpenChange'>) {
  const [options, setOptions] = useState<ReturnType<typeof optionSearch>>()
  const search = useStaticSearch({ from: site.base + '/assets/search.json', search: options })
  function onSearchChange(query: string) {
    setOptions(optionSearch(query))
    search.onSearchChange(query)
  }
  // Results can still belong to the previous query during the search delay.
  const data = search.data?.query === search.search ? search.data : undefined
  return <SearchDialog {...props} {...search} onSearchChange={onSearchChange} data={data}>
    <SearchDialogOverlay />
    <SearchDialogContent>
      <SearchDialogHeader>
        <SearchDialogIcon /><SearchDialogInput />
        {/* The dialog's native result handler listens on the whole panel. */}
        <SearchDialogClose onKeyDownCapture={event => {
          if (event.key === 'Enter') event.stopPropagation()
        }} />
      </SearchDialogHeader>
      {search.error ? <div role="alert" className="p-4">
        Search could not load. <button className="underline" onClick={() => window.location.reload()}>
          Reload the page
        </button>
      </div> : <SearchDialogList />}
    </SearchDialogContent>
  </SearchDialog>
}

export default function Providers({ children }: { children: React.ReactNode }) {
  return <RootProvider search={{ SearchDialog: Search }}>{children}</RootProvider>
}
