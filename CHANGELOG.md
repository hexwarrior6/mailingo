# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed
- **Hover Image Translation Pill**: Replaced permanently injected HTML `<span>` image badges with a Shadow DOM dark frosted-glass floating pill anchored tightly to the bottom-right corner (`6px` inset) of qualifying visible images (`≥ 160×100`, excluding narrow logos, small icons, GIFs, and hidden images) without mutating email DOM. Displays a compact fixed-width (`68×24`) scanning-frame icon (`译此图` / `翻译中`, without popping the top progress banner), plays a bidirectional feathered diagonal light-sweep wipe when revealing translations (left-to-right) or restoring originals (right-to-left), shrinks to a `18×18` standalone checkmark dot once translated, smoothly expands to `68×24` (`看原图`) on hover, and swaps translated/original image sources in-place without reloading the page.

### Fixed
- **Same-Language Skip**: Automatically skipped translation when an email is already in the target language (distinguishing Simplified vs. Traditional Chinese scripts and guarding against mixed-language emails so bilingual content is never missed), avoiding unnecessary LLM calls and Apple Translation same-language errors while keeping `⌘R` Retranslate available as a manual override.
- **Blank Email View on Slow Tracking Pixels**: Revealed `EmailWebView` as soon as the DOM, injected header, and reply-quote disclosures are ready (with a short fallback timer and navigation failure/crash recovery) instead of waiting for `didFinish`, preventing emails with slow or hanging remote subresources (such as read-duration tracking pixels) from staying blank for tens of seconds.
- **Hidden Preheader Padding & Segment Misalignment**: Skipped permanently hidden email preheader blocks and stripped invisible preheader padding characters (`&#8199;&#847;`, `&shy;`, `&zwnj;`, zero-width spaces) from extracted segments without altering original HTML bytes, scanned HTML tag boundaries at the UTF-8 byte level so a Combining Grapheme Joiner (`U+034F`) immediately after `>` cannot swallow `</div>` and hide the email body, and bumped the translation cache pipeline version so stale caches refresh automatically.
- **LLM Translation Stalls & Observability**: Switched LLM body translation to SSE streaming (with automatic fallback for non-streaming endpoints or providers rejecting `stream`), tightened default non-thinking idle timeouts, added runaway-repetition protection, reused a shared `URLSession`, stopped retrying explicit cancellations, and added `os_log` diagnostics for both `EmailWebView` and `LLMTranslationEngine`.

## [0.2.0] - 2026-12-21

### Added
- **Email Subject Translation**: Translated email subjects alongside message bodies (cached without invalidating existing HTML or image caches) and displayed original and translated subjects in the Apple Mail–style header of each reading pane.
- **LLM Thinking Toggle**: Added an "启用思考（推理）" toggle in Translation settings (off by default for faster email translation). Sends `reasoning_effort` for OpenAI-compatible models and `thinking` for DeepSeek models, automatically omitting the parameter if the endpoint rejects it.

### Changed
- **Framed Reading Layout & Two-Row Header**: Used the native window titlebar (`.navigationTitle` with right-aligned retranslate `⌘R` and language selector) paired with a crisp second action row (`原文 / 译文 / 双语`, `跟随 Mail`, `远程图片`), framing the Apple Mail–style reading view inside a softly shadowed rounded container with aligned 24px reading margins. Moved the Apple Mail–style email header (monogram avatar, bold sender, aligned original/translated subjects, recipient summary, timestamp, and animated `详细信息` drawer) into a Shadow DOM header inside `WKWebView` so it scrolls naturally with long emails. Redesigned collapsed reply-history disclosures into a centered hairline divider with a borderless text toggle (`展开历史邮件` / `收起历史邮件`), smooth height/opacity transitions, gentle scroll anchoring when collapsing from mid-quote, dark mode support, and native overlay scrollbars to prevent horizontal layout shift. Added smooth loading, notice-pill, and WebView reveal transitions. Removed the legacy top-left captured-message dropdown, kept the user's configured translation engine active in Developer Mode by default, defaulted the segment table to collapsed, and renamed internal S0 probe labels to Extension Diagnostics.

### Fixed
- **OpenAI-Compatible LLM Compatibility**: Omitted `max_tokens` so GPT-5, o-series, and other OpenAI-compatible models no longer fail with unsupported parameter errors or reasoning-budget starvation on connection tests. Added automatic HTTP 400/422 fallback (cached per endpoint and model) when a provider rejects optional `temperature`, `response_format`, `thinking`, or `reasoning_effort` parameters, and fixed decoding of standard OpenAI error payloads.
- **Full-Bleed Poster Margins**: Automatically dropped the injected default `body` reading margins (and header bottom gap) when an email's dominant top-level wrapper already provides a non-white full-bleed background and inner horizontal spacing, eliminating the white border around poster/newsletter layouts while keeping 24px margins on text emails and respecting sender-defined `body` margins.
- Recognize quoted history in Outlook replies that use a divider and embedded message headers, excluding it from translation and collapsing it by default.

## [0.1.4] - 2026-11-14

### Fixed
- **Email Scrolling Performance**: Eliminated severe scrolling stutter on long emails (such as multi-section newsletters) by removing an O(n²) string distance calculation in HTML tokenization, caching intermediate linkified and rendered HTML templates, avoiding redundant timer-driven SwiftUI updates when selection state has not changed, and caching the deduplicated message store behind a directory-mtime guard so the Mail-selection poll no longer rescans every cached message on the main thread.
- **Local Installation**: Verify the freshly built app before copying it into Applications and register the installed Mail extension.

## [0.1.3] - 2026-10-30

### Fixed
- **Plain-Text URLs and Email Links**: Automatically converted plain-text URLs and email addresses in email bodies into clickable links, matching Apple Mail's data detection behavior without affecting translation cache fidelity.
- **New-Window Link Navigation**: Added `WKUIDelegate` handling so links targeting `_blank` or external windows reliably open in the default browser.

## [0.1.2] - 2026-10-28

### Fixed
- **App Version Metadata**: The app and Mail extension now use the release version and build number instead of XcodeGen's default metadata.
- **Consistent Newsletter Columns**: Preserved image-column proportions across separate event tables, keeping posters equally wide and text consistently aligned.
- **Registration Ticket Layouts**: Retained original container widths, paired tables and mobile layouts so QR codes, logos and wallet buttons keep their intended sizes.
- **Narrow-Window Readability**: Allowed long text to wrap without clipping and multi-column footers to accommodate fixed-size social icons.

### Changed
- **Version-Specific Release Notes**: GitHub Releases now use the matching section of this changelog. Publishing stops if the tag, app version or changelog entry does not match.

## [0.1.1] - 2026-10-23

### Fixed
- **Responsive Text Wrapping**: Fixed body text and marketing email cards getting cut off at the right edge in narrow viewports.
- **Signature & Logo Protection**: Protected signature logo columns from excessive shrinkage and kept multi-icon rows neatly aligned.
- **Eliminated Text Overlap**: Fixed social media icons overlapping with adjacent handle text (e.g. `@caontusg`).
- **Float Clearing for Disclaimers**: Fixed post-signature confidentiality notices and legal disclaimers wrapping awkwardly to the right of shrunk signature tables.
- **Overlay Filtering**: Excluded signature logos and narrow decorative bars from getting intrusive translation badges.

### Added
- **Attachment Images Display**: Standalone attached images without inline CID now render at the end of the email body, matching Apple Mail behavior.

## [0.1.0] - 2026-10-22

### Added
- Initial release of Mailingo for macOS.
- Native Apple Mail translation extension built with MailKit.
- Side-by-side bilingual reading with adjustable pane widths.
- HTML translation that preserves the original email layout.
- CID inline images and remote content controls.
- Image translation badges and OCR integration.
- Reply quote folding and a local translation cache.
