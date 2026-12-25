<div align="center">

<img src="docs/img/logo.png" width="84" alt="Anycast app icon">

# Anycast

**A podcast player for iPhone and iPad with live bilingual transcripts, episode AI Q&A, and audio highlights.**

[Website](https://anycast.website) · [App Store](https://apps.apple.com/app/id6499069246) · [Telegram](https://t.me/+GlVRhl1nEVk2MmNl) · [License](LICENSE)

<br>

<a href="https://apps.apple.com/app/id6499069246">
  <img height="44" src="docs/img/appstore.svg" alt="Download on the App Store">
</a>

<br><br>

<img src="docs/img/main.png" alt="Anycast live bilingual transcript and Ask AI" width="100%">

</div>

## Features

- **Live Bilingual Transcripts** — Follow each sentence as it plays with optional inline translation. Switch between bilingual, original, or translation-only view, search within a transcript, copy plain text, or export subtitles.
- **Episode AI Q&A & Summaries** — Ask questions about the current episode or generate a summary grounded in its transcript. Cited timestamps jump straight to the matching audio moment.
- **Moments & Quote Sharing** — Long-press any line in a transcript to save the quote together with its audio clip in your library, or share a formatted quote card with a timestamp link.
- **Everyday Podcast Player** — Follow shows in a chronological inbox, browse global charts by category and language, organize playlists, and download episodes for offline playback. Includes chapters, playback speed, sleep timer, and Light & Dark Mode.
- **Open RSS & OPML** — Subscribe to any podcast RSS feed directly, send feed links from other apps via the iOS Share Extension, and import or export your subscriptions with OPML anytime.
- **Ad-Free & Private by Default** — Free to subscribe and listen with no ads, no algorithmic feed, and no sign-in required.

## Screenshots

| Inbox | Discover | Moments | Playlist (Dark) |
| :---: | :---: | :---: | :---: |
| <img src="docs/img/shots/inbox.png" width="200" alt="Anycast Inbox"> | <img src="docs/img/shots/discover.png" width="200" alt="Anycast Discover"> | <img src="docs/img/shots/moments.png" width="200" alt="Saved Moments in Library"> | <img src="docs/img/shots/playlist-dark.png" width="200" alt="Playlist with offline downloads in Dark Mode"> |

## Free & Anycast Plus

Listening to podcasts in Anycast is free, ad-free, and requires no account. Signing in includes free starter AI transcripts, episode AI Q&A, and Moments.

An optional **Anycast Plus** subscription (managed through the App Store) adds a higher monthly AI transcript allowance, bilingual subtitles, subtitle export, and account access across your devices.

## Building from Source

Anycast is a native iOS app (iOS 18+, Swift, UIKit, GRDB) located in [`native/`](native/README.md). A bare clone builds and runs without Firebase or RevenueCat configuration (sign-in and in-app purchases degrade gracefully).

```sh
brew install xcodegen
cd native
xcodegen generate
open Anycast.xcodeproj
```

- Build, test suites, and local configuration: [`native/README.md`](native/README.md)
- CI workflows and release process: [`.github/workflows/`](.github/workflows/), [`AGENTS.md`](AGENTS.md)
- On-device database compatibility and frozen fixtures: [`test/fixtures/README.md`](test/fixtures/README.md)

## License

Anycast is licensed under the MIT License — see [LICENSE](LICENSE) for details.
