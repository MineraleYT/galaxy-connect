<!--
Open the pull request against `dev`, not `main`: `dev` is merged into `main` for each release.
Title: what changes, as a sentence ("Drop dead Wi-Fi links so clips fall back to Bluetooth at once").
-->

## What changes

<!-- What someone using the app will notice, then the code changes worth knowing about. -->

## Why

<!-- The problem or the cause found. Link the issue: "Closes #123". -->

## Verified

<!-- Tick what you ran, and say what you tried by hand and on which devices. Say plainly what you didn't check. -->

- [ ] `swift test` passes
- [ ] `bash scripts/build-app.sh` builds
- [ ] `python3 -I scripts/update-strings.py --check` passes
- [ ] Tried in the app with a real device: <!-- model, One UI version, macOS version -->

## Checklist

- [ ] The base branch is `dev`
- [ ] New interface text is in Italian in the code, with its English translation in `Localizable.xcstrings`
- [ ] Logs don't print tokens, keys, clipboard contents or other private data as public
- [ ] Protocol findings are written down in `Sources/GalaxyConnect/Research` and code that only research needs stays behind `#if DEBUG`
- [ ] UI changes come with a screenshot (demo mode: `GALAXY_CONNECT_DEMO=1`), in light and dark
- [ ] The README is updated if what a user sees or has to set up changed
