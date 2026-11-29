# iPhone location → GitHub → daily review

This personal beta adds a location-only feed to the existing iPhone app. It does not export calendars, activity tags, browser history, or the existing timeline. Calendar interpretation and changes remain owned by the existing review/calendar chats.

## Install and connect

1. Install the signed `Deep Focus Companion.app` with Xcode/devicectl on the registered iPhone. This is a development build, not an App Store/TestFlight download. It needs a valid development profile.
2. Open **Location for your daily review → GitHub setup**.
3. The default is `timeowilliams/cursor-skills`, branch `main`. Its private visibility was verified during implementation; the app checks visibility again before every upload batch.
4. In GitHub, create a fine-grained personal access token restricted to that repository with **Contents: Read and write**. Enter it directly in the phone's secure field, not in a chat. It is stored only in the device Keychain, accessible after first unlock. Never bundle a token into the app. The token has repository-wide Contents access; GitHub does not scope it to this folder.
5. Tap **Save and start location sharing**, grant When In Use, then tap **Allow background location** and grant Always. If iOS defers the prompt, use Settings → Deep Focus → Location → Always. Precise Location improves venue discrimination; the stored accuracy reflects the location fix.
6. Tap **Capture and sync now**. Check **Last observed**, **Last uploaded**, and queued count. The review reader can then fetch the file directly from GitHub.

## Data contract

Files: `data/location/<device UUID>/<UTC YYYY-MM-DD>.json`.

Each file contains `schemaVersion: 1`, `deviceID`, `utcDay`, `uploadedAt`, and `observations` containing `id`, `observedAt`, `receivedAt`, `latitude`, `longitude`, `accuracyMeters`, and `timeZone`.

Coordinates retain Core Location's supplied precision, unlike the older separate coarse-place export. This is explicit opt-in. File timestamps use UTC ISO 8601 (whole seconds); each observation also retains the phone's timezone. For a local calendar day, read every overlapping UTC date and filter observations into that local day. No place name or activity is guessed. Raw payloads and credentials are not logged.

The phone is assumed to accompany its operator, as requested. Observations establish the phone's location, not the operator's activity. An observation's age comes from `observedAt`, not upload time. Delayed observations retain their original timestamps. Missing readings mean unknown location; do not fill gaps with a previous point or fabricate event durations.

## Cadence and delivery

- Standard background Core Location at hundred-meter desired accuracy, with automatic pauses, plus significant-change monitoring for movement-triggered recovery. Save at most one ordinary reading per 15 minutes of observation time. Manual capture can save sooner.
- This samples callbacks, not an exact background timer. There may be no new reading when stationary, suspended, force-quit, location is disabled, or before first unlock after reboot. Background delivery and battery cost require a physical-phone trial.
- Atomically save accepted readings before attempting upload. If connectivity fails, keep them locally. Retry on future location callbacks, restored connectivity while running, app open, the foreground retry timer, or **Retry queued uploads**. iOS may delay all retries while suspended; no guarantee of upload immediately when service returns.
- Serial Contents API GET/merge/PUT, current SHA, bounded conflict retries, stable observation IDs. A lost success response does not create duplicate observations or another commit on retry. New samples arriving during upload stay queued.
- Stop cancels future collection and pending network work. An already accepted GitHub request cannot be recalled. Queued readings remain until resume or **Delete queued readings**. GitHub history retains previously uploaded locations even if a current file is deleted.
- Existing calendar and coarse-visit features remain available but are not dependencies of this feed.

## First physical test (pending)

Install; configure token; collect and upload a real reading; fetch through the review reader. Lock the phone, move between places, test poor service/airplane mode, then reconnect. Verify timestamps, no duplicate IDs, pending queue survives relaunch, stop prevents new records, and record overnight battery use. Keep the review's calendar owner unchanged. No live phone or real-data sync claim is justified by the automated tests.

## Sources

- [Apple: background location](https://developer.apple.com/documentation/corelocation/handling-location-updates-in-the-background)
- [Apple: significant-change monitoring](https://developer.apple.com/documentation/corelocation/cllocationmanager/startmonitoringsignificantlocationchanges())
- [GitHub: repository Contents API](https://docs.github.com/en/rest/repos/contents#create-or-update-file-contents)
