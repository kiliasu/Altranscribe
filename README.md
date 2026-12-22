# Altranscribe for iPhone and iPad — screenshots

Round 0.12.0 (build 17), branch `devIOS` at `5dc5f71`. This branch is a single commit that every round replaces. From this round on it holds only the screens the round changed, as lossless WebP: the same pixels as the PNG, less than half the size.

New in 0.12.0: the first page says which app this is.

- Its large title, and the iPad sidebar's, is "Altranscribe" in both languages; it collapses into the bar as the list scrolls. On an iPad, choosing several still puts the count there.
- An empty library keeps the title exactly where it is with rows, and shows the app's icon over "No Transcripts" / 暂无记录 in place of a grey waveform. Beside an iPad's sidebar the icon is on the empty page and the sidebar has the words alone.
- Settings ends with one row for the app: its icon, its name, and the version under it.

Simulators: iPhone 18 Pro and iPad Pro 11-inch (M5), iOS 27.0. Each picture comes twice: `light-en` and `dark-zh`. Sample content only: a made-up library and the solar-panel lecture used by the other platforms' pictures. No real key is used and no outside service is called.

| File | What it shows |
| --- | --- |
| `iphone-empty-…` | The empty library: title, icon, "No Transcripts" / 暂无记录 |
| `iphone-library-…` | The library with transcripts, the title in the same place |
| `iphone-scrolled-…` | The same list scrolled: the title small, in the bar |
| `iphone-select-…` | Choosing several: the title stays, the count is between the two actions at the foot |
| `iphone-settings-…` | Settings: the app's row is the last |
| `iphone-ax5-empty-…`, `iphone-ax5-library-…` | The first page at the largest text size, empty and with transcripts: the name is whole |
| `iphone-ax5-settings-…`, `iphone-ax5-settings-end-…` | Settings at the largest text size, from the top and scrolled to its end: the icon above the name and the version |
| `ipad-library-…` | iPad full screen: the name over the sidebar's list |
| `ipad-empty-…` | An empty library on iPad: the words in the sidebar, the icon on the empty page |
| `ipad-settings-…` | Settings in the iPad's form sheet |
| `ipad-narrow-library-…` | The narrowest window, 375 pt: one column, the iPhone's page |
| `ipad-split-…` | The app tiled into the left half of the screen |
