# Noct Gallery 1.0 release candidate

Noct Gallery 1.0.0 (15) builds on the published 0.6.0 (14) release and incorporates the unreleased 0.6.1 improvements.

## What’s New

- Get straight to your private library, camera, Files import, or Photos after setup.
- Save a search or a set of filters as a Smart Album. Your results update as your private library changes.
- Tap a fullscreen photo to hide its controls or double-tap to zoom. Add tags to a selection while preserving each item's existing tags.
- Edit each photo or video in a sharing batch. Add redactions, trim clips, silence intervals or remove a video’s audio, then review each encoded copy in one place.
- Jump to the reference frame of a face that needs a tracking adjustment. Zoom into an exported photo or step through an exported video frame by frame. If an oval slips, choose **Edit This Frame**. Fix that frame alone or follow the same face for up to 12 more frames. Gallery reports where it stopped if the face becomes hard to distinguish.
- Apply a solid black cover or blur to sensitive details. Draw a rectangular cover by hand or let Auto Redact create an adjustable outline. Either can move with video keyframes.
- Auto Redact finds faces, likely sensitive text, codes and optionally documents on-device. It sizes and tilts editable face ovals and follows detected corners for text, codes, and documents. In video, applied ovals move, resize, and tilt with each face. Gallery can reconnect a face after a brief occlusion or a short exit and return through the same edge.
- Select items across filters and clear hidden selections in one tap. Gallery refreshes Photos access when you return from Settings and skips copies already saved when you retry a partially completed share extension import.
- All features are available without a purchase. Ratings and support are in Settings.

## Validation

- The native iOS-on-Mac suite passed 161 tests, including bulk tag preservation, fullscreen zoom, face-tracking review, older vault compatibility, and redaction coverage in exported photos and videos.
- The iPhone 17 Simulator passed 160 tests. Coverage includes keeping a manual oval adjustment as a face moves, stopping at the first obscured frame, restoring the prior track after a partial match, and preserving adjacent 60 fps keyframes. A separate UI test changed the correction range from five frames to one frame and then three more frames before preparing a fresh batch preview. One test required the on-device Apple Intelligence model and passed on the Mac. Three separate Vision classifier cases also ran in the native suite.
- The iPad Pro 13-inch Simulator passed 38 focused cases, including first-use, Auto Redact, and mixed-batch screen rendering.
- After adding outline masks, 39 focused tests passed on each simulator. The rotated QR code was unreadable in the exported preview, and the bundled portrait retained its padded rectangle when the simulators returned weak facial landmarks.
- The unsigned iOS Release build passed. The app and the import extension both report 1.0.0 (15), share the production App Group, and contain no tip product configuration or test fixtures.

Physical-device camera, Photos, face and document recognition, and system share-sheet checks remain pending, along with a signed distribution archive.

## App Review

Choose app protection, then use **Import from Files** with disposable photos and a video. In Private, filter the library, open **Sort & Filter**, and save the view as a Smart Album. Change an item so it meets the rules and reopen the album. Select several items and choose Share. Use **Auto Redact** on a sample with visible text, then check and adjust the applied covers. Switch items and prepare the preview. Open and mark each encoded copy reviewed before sharing the batch.

### App Store description

Noct Gallery gives your photos and videos a private home on iPhone and iPad. Organize them in an encrypted library, capture directly with the private camera, and save searches and filters as Smart Albums. Choose what you share with solid covers, blur, video trimming and audio controls, then inspect the encoded files before sending them. All features are available without a purchase.

### Privacy policy changes

Add this to the paragraph about organization and search.

> Smart Album names and explicitly saved filters and search terms are stored in your encrypted private library. Smart Album matching is performed on your device. Opening a Smart Album does not submit its search to the optional AI phrase interpreter.

Replace the paragraph about tips and reviews under Choices and deletion.

> The review button opens the App Store. Apple handled optional tips in earlier versions of Gallery. You can change permissions in iOS Settings. Use Purge and Reset before uninstalling to explicitly remove Gallery’s Keychain records.

The current policy is recorded in the [published policy snapshot](PrivacyPolicy-2026-10-17.md).
