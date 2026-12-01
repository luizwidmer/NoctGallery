# Noct Gallery 0.6.1 release candidate

This unreleased candidate was superseded by [Noct Gallery 1.0](Release-1.0.0.md).

The app and import extension are set to **0.6.1 (15)**. The candidate updates the published 0.6.0 (14) with clearer library controls, fixes to import and editing, and removal of optional tips.

## What’s New

- See how many items match your filters and clear filters when a view is empty. Deselect items outside the current view in one tap. Delete confirmation includes any hidden selections.
- Add a blur area without dragging and use precise controls to place it.
- Photos access updates after you return from iOS Settings. Gallery asks you to connect Photos before browsing it.
- Retrying a partially saved share skips files already in the encrypted inbox.
- Photo edits stay reversible when you replace saved metadata, and sharing applies each edit once.
- Optional tips have been removed. Reviews and support are available in Settings.

## Validation

- Native iOS-on-Mac functional suite passed all 126 tests, including the Photos permission, failed vault unlock and photo metadata regressions.
- iPhone 17 Simulator passed 122 tests. The local language-model test skipped when the model was unavailable, and the three classifier tests documented as unreliable on this Simulator runtime ran in the native suite.
- iPad Pro 13-inch Simulator passed all 13 focused tests, including render checks for Settings and Smart Search.
- The unsigned iOS Release build passed. The shipping app and import extension both report 0.6.1 (15) with the same App Group. The app bundle includes the review, support and privacy links and has no tip product configuration or test fixtures.

Physical-device checks and a signed distribution archive are pending.

## App Review notes

On first launch, set a PIN, save protection, and choose Get Started. To check Photos access, open the Photos tab, change Gallery’s Photos access in iOS Settings, then return to Gallery. To check filtered selections, select a photo and a video, switch the media filter, and use Deselect Hidden. To check the blur controls, open a private photo, choose Share, then Add Blur Area. Check the encoded preview before sharing. Use disposable media for import and deletion checks.

## App Store description and privacy policy

For the App Store description, replace the closing line about optional tips with “English interface. All features are available without a purchase.” Add the What's New copy above to the new version. The [published 0.6.0 listing](AppStore-0.6.0.md) is the reference for the rest of the description.

For the privacy policy, replace the paragraph about tips and reviews under Choices and deletion with the following text. [Published privacy policy snapshot](PrivacyPolicy-2026-10-17.md)

> The review button opens the App Store. Apple handled optional tips in earlier versions of Gallery. You can change permissions in iOS Settings. Use Purge and Reset before uninstalling to explicitly remove Gallery’s Keychain records.
