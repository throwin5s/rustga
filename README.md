# rustga
a lightweight, manga/manhwa/manhua reader built in rust. Mihon extensions supported.

## Platforms

macOS is the supported platform. The reader core is plain Rust and should build on
Linux and Windows, but neither is tested or packaged: Windows support is paused
until the macOS and iOS work is done.

The SwiftUI app is the supported host. The older egui desktop (`cargo run`) is kept as
legacy; both hosts share the same `library.json` and the same downloads.

## Downloads

Open a series and choose **Download all** from its menu, **Download Next Unread**, or
**Download** beside an individual chapter. Download all follows the visible chapter
list and its **Hide duplicate releases** setting. Progress and **Cancel download**
appear on the series screen. Repeating a download resumes saved pages.

The **Downloads** tab lists saved manga for the source picked on that tab. Open a manga
there to read completed chapters offline. Downloads are kept in the app's data
directory, separately from the temporary page cache, and are not automatically
evicted. A chapter is marked downloaded only after every page is saved. Cover
images are saved when available; a blocked cover does not prevent chapter downloads.

Downloaded pages also get a bounded display-ready cache to avoid repeated image
decoding. The series screen prepares opening pages in the background (prioritizing
the hovered chapter), and the reader retains recently used page textures. Existing
downloads are prepared automatically when used; no redownload is needed.

## Library and categories

The bookmark on a series page saves it; press it again to file the series into
categories. Categories are the reader's own shelves, managed under
**Settings → Categories**.

Five shelves fill themselves from what has been read, so a series never has to be
filed by hand: **Reading** (started, chapters left), **Caught Up** (every chapter read
on a series that is still running), **Behind** (every chapter had been read, and the
series has new ones since), **Completed** (every chapter read on a finished series) and
**Not Started**.

Chapters are marked read by reading them. Marking one earlier, or a range in
**Select Chapters** mode, lives in the chapter row's menu rather than in a checkbox
on every row.
