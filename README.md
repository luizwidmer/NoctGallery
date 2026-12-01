<p align="center">
  <img src="NoctGallery/BrandAssets/NoctGalleryAppIcon.svg" alt="Noct Gallery icon" width="112">
</p>

<a id="noct-gallery"></a>

<h1 align="center">Noct Gallery</h1>

<p align="center"><strong>Private photos and videos. Deliberate control over what you share.</strong></p>

<p align="center">
  <a href="#overview">Overview</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#features">Features</a> ·
  <a href="#security-and-privacy">Security</a> ·
  <a href="#documentation">Documentation</a>
</p>

## Overview

Noct Gallery combines an encrypted private library, an in-app camera, and
media export tools for iPhone and iPad. Keep originals in Apple Photos,
work with private copies, and choose which metadata travels with a share.

| Detail | At a glance |
| --- | --- |
| Platform | iPhone · iPad |
| Built with | SwiftUI · PhotoKit · AVFoundation |
| License | [AGPL-3.0-or-later](LICENSE) |

<a id="build"></a>

## Quick start

Run commands from this repository.

Requirements: Xcode 26.6, iOS 26 SDK, and the Noctweave public security-key package. The Xcode project references `../PICCP Project/NoctweaveSecurityKeys`, including its pinned YubiKit sources. Place that checkout beside NoctGallery or update the local package reference in Xcode. No proprietary messaging-client or relay-app source is used.

```sh
xcodebuild -project NoctGallery.xcodeproj -scheme NoctGallery \
  -destination 'generic/platform=iOS Simulator' \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES EXCLUDED_ARCHS=x86_64 build

xcodebuild -project NoctGallery.xcodeproj -scheme NoctGallery \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -parallel-testing-enabled NO \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES EXCLUDED_ARCHS=x86_64 test
```

Tests use isolated temporary storage and in-memory credential stores. A Simulator build does not validate a physical camera, Face ID hardware or a connected USB key. The local FIDO2 flow needs no associated-domain or NFC entitlement. A separate review installation can be built by overriding `GALLERY_APP_BUNDLE_IDENTIFIER` and `GALLERY_DISPLAY_NAME`; the import extension and App Group identifiers follow that bundle identifier. Disposable screen-rendering tests require an identifier ending in `.gallery-features.visual-review` and otherwise skip.

Physical builds must provision the main app and `NoctGalleryImport` extension with their shared App Group, `group.<GALLERY_APP_BUNDLE_IDENTIFIER>`. Open and unlock Gallery once before using its share-sheet import destination. Signing and App Group registration in the Apple developer account are separate from a Simulator or unsigned build.

## Features

| Workflow | What you can do |
| --- | --- |
| Private library | Browse Photos, copy cleaned media, or move supported originals into encrypted storage. |
| Viewing | Open fullscreen immediately, navigate a filmstrip, and edit/share/inspect from the viewer. Adjustable grid density, date groups and an iPad album sidebar. |
| Private camera | Capture directly into Gallery, with tap focus, exposure, zoom, grid, flash and photo timer controls. |
| Deliberate sharing | Use blur or solid covers, track redactions, trim clips and silence audio. Edit each item in a batch and review the encoded copies before sharing. |
| Smart Search | Off by default. On-device object/scene tags, editable synonyms and local AI interpretation on supported Apple Intelligence devices. Tags and synonyms stay encrypted. |
| Organization | Encrypted albums, favorites, tags, captions and notes. Save frequently used filters and searches as Smart Albums that update with the library. |
| Photo editing | Crop corner handles, aspect ratios, precise buttons, undo/redo, original comparison and brightness/contrast/saturation. Recipes preserve original bytes. |
| Import | Preserve supported original files from Files or the encrypted share-sheet inbox, continue after individual failures, cancel pending work and retry failed files from a per-file report. |
| Recently Deleted | Optional encrypted recovery, off by default, with seven-day retention. Restore or delete permanently; duress/reset bypass recovery. |
| Library tools | Inspect storage by album/item, review exact and visually similar duplicates, and optionally enable encrypted on-device text search. |
| Sharing presets | Save photo format/size/quality, video size/frame rate, audio removal and optional metadata together. Optional video output up to 4K/60 fps alongside smaller presets. |
| Metadata editing | Save metadata presets and choose optional coordinates by map, search, or numeric input. |
| App protection | Require a PIN, biometrics, a compatible physically connected USB FIDO2 key, or every selected factor. |
| Duress actions | Reset local storage or retain selected items under a newly rotated key; rehearse with isolated sample media. |

### Move or copy

**Move to Private Gallery** preserves the original file bytes and embedded metadata, verifies the encrypted copy, then asks Photos to delete its original. If saving, verification or deletion fails, the Photos original stays. Cancelling deletion keeps the encrypted copy; the same screen offers **Remove Photos Original** to retry without importing another copy.

Moves support JPEG, PNG, HEIC/HEIF, MOV, MP4, M4V, system-recognized RAW images, RAW/photo pairs and Live Photos, up to 1 GB across all components. Every component is encrypted and compared with its original before Photos deletion. Live Photo motion plays from the private detail screen. RAW/photo pairs use the rendered companion for ordinary viewing. Edited assets and unknown resource combinations remain in Photos rather than silently losing a component. **Copy to Private Gallery** keeps the Photos source and uses a cleaned/re-encoded import.

Photos deletion can sync through iCloud Photos and leaves the item in Recently Deleted for up to 30 days. Clear that album in Photos for immediate permanent removal. Gallery does not promise to erase external copies or backups.

### Export profiles

Still images are rebuilt from pixels. Video and audio are re-encoded as
H.264/AAC MOV. The default is up to 1080p/30 fps; optional presets reach
4K/60 fps where the source and device support it. Output never upscales the
source or increases its frame rate. Exports use SDR Rec.709, including when the
source is HDR. Video inputs remain limited to 4K, 10 minutes and 1 GB.
Apple Photos originals remain unchanged.

Metadata presets include 21 camera models across eight manufacturers and
40 camera/lens combinations. Use compatible randomized or manual exposure,
vary dates and time zones, add an optional GPS area, omit camera identity, or
strip optional metadata entirely. Maps uses an explicit place search; Gallery
does not request your current location.

**Prepare Share** lets you draw or add a rectangular blur or solid black cover, control its position and size, and undo or redo changes. **Auto Redact** uses on-device recognition to place editable covers over faces, likely sensitive text, and QR codes or barcodes. It fits an oval over the padded face area and follows the head tilt when detected and coverage fits in the frame. Text, codes, and documents follow reliable detected corners or use padded rectangles. Enable **Documents** in Detection Options to cover detected pages, or choose **All text** for broader text coverage. Choose **Suggest Areas** to review detections before applying them.

For video, Auto Redact scans the current frame. Choose **Track Face Ovals Through Clip** in the Video section to follow each applied face oval as the face moves, changes size, and tilts within the trim. Gallery can resume a cover after a brief occlusion or a short exit and return through the same edge. The oval clips at the frame edge and disappears while outside it. Gallery retains the existing cover and asks for review when it cannot finish the track. You can adjust covers with manual keyframes, remove an audio track, or silence selected intervals. Blur preserves coarse color and shape. Solid covers replace the selected pixels before encoding. Review the whole encoded copy, especially around crossings, exits, and returns.

A sharing batch supports up to 20 items. Set output and metadata options once and edit redactions, trimming and sound for individual items. The review screen opens the actual encoded copies and shows their size, audio and inspected metadata. Mark each copy reviewed to open the system share sheet for the batch. The combined export limit is 512 MB, or 1 GB with a 4K or 60 fps setting. Actual file sizes are checked during and after encoding.

If face tracking needs review, select a face in the Video section to jump to its reference frame and adjust its oval. In Review Export, choose **Inspect Photo** to zoom and pan across the encoded copy. For a clip, play up to a moment you want to check and choose **Inspect Video**. Step forward or backward one frame at a time, drag the slider to jump ahead, or zoom in on a face.

If the blur slips, tap **Edit This Frame** and move or resize the face oval. **Apply correction to** defaults to **This frame only**. Choose **Follow next 3 frames**, **Follow next 5 frames**, or **Follow next 12 frames** to carry that placement forward as the face moves. Near the end of the clip, Gallery offers the remaining frames. If Gallery loses the match, it reports how far it followed and resumes the previous track on the next frame. Tap **Prepare Preview** to inspect the corrected export.

Photo tagging, AI phrase interpretation and text indexing are **off by default**, including for existing vaults with no saved preference. Smart Search is hidden on devices that do not support Apple Intelligence. On supported devices with Apple Intelligence off or its model not ready, its entry points and AI controls are gray and disabled, with an explanation in Settings. Gallery rechecks availability when returning to the foreground; saved opt-ins cannot bypass it. Background tagging and interpretation stop when support is unavailable.

With Apple Intelligence enabled and ready, open **Library Tools → Smart Search**, or **Settings → Smart Search**, and enable **Find objects and scenes**. Apple's on-device image classifier generates English object/scene labels regardless of the device's display language. Existing and newly imported private photos are tagged while unlocked, with up to 24 labels per photo and 500 photos per batch. Work continues through remaining batches, can be paused/resumed, and stops on lock. Open a photo to review, remove or refresh its AI tags. Crop/rotation edits invalidate them. Turning Smart Search off cancels tagging and deletes its tags while retaining your own metadata and synonyms. The existing 4 MiB encrypted organization limit applies; an indexing error pauses work and is shown in Smart Search.

**Search Synonyms** lets you add, edit or remove the built-in synonym groups, or restore defaults. For example, link `sunglasses, shades, óculos de sol`. Changes apply to existing tags immediately, without retagging photos. Groups are encrypted with your library and support up to 100 groups of 2–12 terms. Search also includes your tags, captions, notes and enabled text recognition. A keyword query such as “headphones travel” retains its required travel context.

**Interpret search phrases with AI** uses Apple's local Foundation Models on eligible devices with Apple Intelligence enabled and its model ready. Free descriptions such as “the things you wear on your ears to hear music” can resolve to headphones; supported-language wording can resolve to the same English tags. This is independent of the synonym groups. English `and`, `or`, `without` and Portuguese `e`, `com`, `ou`, `sem` have deterministic subject-combination/exclusion rules; mixed AND/OR expressions are left to literal search. The UI shows the interpreted subjects and explains that actions, positions, dates, colors and other details are not verified by object tags. Ordinary matching and explicit keyword context take priority. Interpretation receives only the current subject phrase and up to 256 actual recognized label names, with no photos, captions, notes, tools, conversation history or cloud fallback. It keeps one temporary plan, clears it on lock and falls back to words/synonyms on unavailability or invalid output. Recognition and interpretation can make mistakes; this is not an exhaustive object inventory.

Albums, tags, favorites, captions, notes and photo recipes are encrypted in the vault and available only while unlocked. Search includes album names, tags, captions and notes. Optional **Private Text Search** reads text on-device and saves an encrypted transcript in the vault; disabling it deletes those transcripts. No system search index is created. Text indexing checks up to 500 photos per run. Duplicate review compares authenticated original bytes for up to 500 items and visual similarity for up to 300 photo thumbnails; select a batch to choose which items are scanned. Similarity is a suggestion, and deletion is always manual. Batch organization and deletion accept up to 500 selected items. Deleting an album keeps its media.

Saved crop/rotation/straightening and light/color recipes apply to private previews and newly shared copies. The photo editor offers corner handles, fixed aspect ratios, precise non-drag adjustments, original comparison and a bounded undo/redo history. The video editor shows a frame filmstrip, a transient audio waveform, trim boundaries, selected blur keyframes and muted intervals; frame and keyframe buttons provide precise navigation. Resetting a recipe restores the original view. The storage dashboard reports Recently Deleted storage separately from active encrypted item bytes, original media bytes, album totals, largest items and temporary work/export files. Items in multiple albums contribute to each album total.

### Browsing, search and recovery

Tapping a gallery item opens fullscreen with a neighboring filmstrip and direct favorite, edit, share, information and delete controls. Choose a two-, three- or four-column phone grid (twice that on iPad) and optional month grouping. iPad has an album/tools sidebar. Filtered views show how many items match. While selecting, use **Deselect Hidden** to keep only the items shown, or retain the full selection across views. Appearance choices use protected app settings.

Tap a fullscreen photo once to hide or show the controls, or double-tap to zoom. Deleting the current item moves to a nearby item in the viewing order. In **Albums & Tags**, **Add** merges tags into each selected item and **Replace** lets you confirm a new set for the entire selection.

After choosing app protection on first launch, you can go directly to the private library, open the private camera, import from Files, or open the Photos tab. Photos and camera access are requested when you choose to use those sources.

Use **Smart Albums** to save a named search or a set of library filters. Matches update as items are added, edited, restored, or deleted. Rules can combine media type, format, tag, favorites, album membership, capture dates, minimum video duration and search text. Smart Albums use the local search index and do not run AI phrase interpretation. Their names and rules stay inside the encrypted vault.

Search ranks saved textual matches before recognized objects and inferred subjects, and shows the reason for each match. Explicit English scopes use actual stored metadata: `photos coffee last month`, `type:video bicycle in 2025`, or `album:"Weekend Away"`. Date ranges have an exclusive end and respect the local calendar; album scopes require real membership. The subject alone is sent to the optional local interpreter. A transient incremental search index avoids repeated normalization; lock drops it. Private thumbnails use a 24 MiB/128-item memory cache, discarded on recipe changes, memory warnings and lock.

**Recently Deleted** is off until enabled in Settings. Ordinary deletion then retains the encrypted originals and organization for seven days. Retained items are excluded from browsing, search, analysis and sharing; restore them before opening or exporting. Expired files are removed on the next unlock or foreground refresh while unlocked. Permanent deletion is available immediately. Disabling recovery with retained items requires either restoring them or explicitly confirming their permanent removal. Duress and Purge/Reset bypass the bin, even if a retained-decoy selection previously included a deleted item. Recovery cannot restore media deleted before it was enabled or copies erased by duress/reset.

### Files and incoming shares

The Files importer accepts up to 20 supported images or videos at a time, bounded to 1 GB per file and the image/video decode limits. It detects the actual media format, encrypts preserved originals and verifies them before completing an import. It never deletes the source in Files. An individual failure does not stop later files. A per-file report offers retry for failed/cancelled files without importing successful files again. Cancel stops pending files and cancels active conversion. Retry URLs and source filenames remain in memory and are cleared on lock; after relaunch, select Files sources again. Incoming failures remain encrypted in the queue.

Gallery's share extension encrypts incoming files directly into a protected, backup-excluded App Group inbox using a public recipient key. The vault key and recipient private key remain available only to the main app. The inbox holds at most 20 files and 1 GB total; open Gallery and unlock to import or discard them. Queued files are removed only after the vault copy verifies. The extension does not unlock or expose the private library. This is a local iOS import destination; no account, relay or transfer service participates.

### App protection

Ordinary authentication runs Key → Biometrics → PIN, requiring every selected
factor. Backgrounding or manually locking the app discards active private
media keys and playback files.

An optional PIN-only waiting screen hides biometric and key hints. Hold the
Gallery logo for six seconds to start ordinary checks; the visible field still
accepts duress PINs. In this mode, no biometric prompt starts automatically.

Connect a FIDO2 key by USB. Gallery creates and verifies challenges on-device using a short-lived `localhost` page in Apple's ephemeral authentication browser. No account, hosted authentication service, associated website, or internet connection is required. The browser handles key PIN and touch prompts and supports standard USB FIDO2 independently of the older SDK's FIDO-over-CCID requirement. Keys must support ES256 and user verification. Registration includes a fresh assertion before a credential can be saved.

Gallery's NFC scanner and permissions are removed. Apple's own security-key sheet controls its connection options and may offer NFC on capable devices. Existing registrations keep their original `noctgallery-app-lock.invalid` scope and USB smart-card path, which requires compatible FIDO over CCID (YubiKey 5.8+). Re-register after unlocking to use the new local flow; credentials are never silently migrated or bypassed. See [local FIDO2 design](Docs/LocalFIDO2.md).

When a duress action retains selected items, Gallery re-encrypts them with a
new storage key and makes the duress PIN the sole ordinary unlock PIN.
Interrupted actions resume before unlocking.

Duress practice is implemented but temporarily hidden from the app. Its isolated sample vault and tests remain available in the code; there are no navigation entry points.

<a id="important-boundaries"></a>

## Security and privacy

The private gallery is on-device storage, excluded from backup. Gallery has no sync, account or key recovery service. Forgotten required credentials require a destructive reset. Biometric checks use the device's enrolled biometrics without a passcode fallback; protect the device passcode and enrollment settings.

A private camera still uses Apple's camera hardware, permission system and capture indicators. It bypasses the Photos save workflow, not iOS security. A clean conversion changes encoding and may reduce resolution, frame rate, dynamic range and audio channels; it is not an archival copy of the original. Shared copies of Live Photos/RAW items are rendered stills; their original components remain in the vault. RAW editing, depth, spatial video, subtitles and additional audio tracks are not preserved in clean exports.

PhotoKit may download iCloud-backed media. Maps and place search contact Apple. The review button in Settings opens the App Store. Gallery has no developer-operated upload service, analytics or advertising. Sharing gives the selected destination a decrypted file. Temporary media is protected, excluded from backup, and cleared after use, on lock and at launch.

Decoy metadata is optional synthetic data based on documented equipment. It is not a camera's authentic signature or evidence of origin. Pixels, sound, recognizable scenes, generated-value patterns and external copies can still identify media. Duress actions only affect Gallery's storage; they cannot revoke shared copies or erase Apple Photos originals. Read [SECURITY.md](SECURITY.md) for the full boundary.

## Documentation

| Read | For |
| --- | --- |
| [1.0 release candidate](Docs/Release-1.0.0.md) | First use, Smart Albums, batch sharing and solid covers |
| [0.6.0 implementation and validation](Docs/Release-0.6.0.md) | Fullscreen, recovery, search, editing, import and quality changes |
| [Metadata and format guide](Docs/MediaMetadata.md) | Formats, presets, and conversion tradeoffs |
| [Security model](SECURITY.md) | Storage, authentication, and reporting |
| [Smart Search and blur verification](Docs/Validation-2026-10-09-SmartSearch.md) | Object/context searches, detection, encoded blur and execution limits |
| [Search language and default-state verification](Docs/Validation-2026-10-09-SearchLanguage.md) | Editable synonyms, real local AI queries, opt-ins and hidden/gray states |
| [Library tools verification](Docs/Validation-2026-10-06-LibraryTools.md) | Earlier library feature tests and rendered screens |
| [Earlier verification record](Docs/Validation-2026-09-17.md) | Earlier tests and physical-device limits |
| [0.2.0 release notes](Docs/Release-0.2.0.md) | Build evidence and release preparation |
| [Privacy policy](Docs/PrivacyPolicy-2026-10-17.md) | Published policy for local storage, optional on-device AI, analysis and sharing |

<a id="contributing-and-security"></a>

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) before proposing changes. Report
vulnerabilities privately using [SECURITY.md](SECURITY.md).

## License

Copyright (C) 2026 Luiz Widmer. Noct Gallery is free software licensed under
the [GNU Affero General Public License v3.0 or later](LICENSE).
