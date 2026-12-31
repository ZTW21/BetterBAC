# Pourtime

An iOS drink journal with timestamped entries, live average drinking pace, and past-hour intake. It describes consumption history and does not estimate BAC, impairment, or sober time.

- Average pace: US standard drinks / elapsed hours since the first entry, using a disclosed five-minute minimum.
- Past-hour intake: entries in (now − 60 minutes, now]. One US standard drink = 14 g alcohol.
- Active entries support consumption-time editing, deletion, custom volume/ABV, and 0% ABV.
- End & Save archives a session. A next chronological entry after an eight-hour gap starts another log; this is organizational only.
- Optional name/photo, local storage with private iCloud sync, migration of legacy drink history, and the existing Remove Ads entitlement.

Open BetterBAC.xcodeproj to build the iOS app (deployment target iOS 17.6). The product/bundle identifier remains unchanged for existing users.

Run core regression tests with `swift test --scratch-path /tmp/PourtimeCoreTests`. These compile the same calculation, persistence, and session-management sources as the iOS app; they use isolated UserDefaults suites.

## Private iCloud sync

After the introduction, an empty journal can start syncing automatically when iCloud and iCloud Drive are available. Confirm an existing journal in Profile → Settings before its first sync. Settings shows progress, last sync time, retry, removal and a per-device switch. Turning the switch off preserves both copies. Introduction acceptance, ad consent, purchases, Live Activity state and sync controls stay on the device.

### Sync invariants

- Record the observed iCloud identity before account lookup. Confirmation covers that identity and the verified account together. Bind the account before the first pull. A changed identity needs fresh confirmation and a different account cannot take over a bound journal.
- Each session header, drink, profile and pace target has its own revision. The latest edit time wins, with a UUID tie-breaker. Legacy copies yield to cloud edits. Deletion is final for a drink or session ID. A deleted session suppresses even late children. A profile or target can be created again.
- Rank open logs by latest drink time and then session ID. Other open logs appear in history until the next edit or download reranks them. Deleting the last drink hides its empty log. End & Save and Clear All settle visible competitors. Displayed archive bounds can expand without revising the saved header.
- Save each page, unresolved children, zone generation and cursor together. Upload only after the final page. Each queued key has a value or a deletion marker. Acknowledge only the revision sent or superseded by the server.
- Initialize a generation fence separately in the journal zone. Every upload atomically updates the existing fence using its fetched change tag. A delayed zone creation cannot authorize a stale batch. Fence records stay out of journal values and deletions.
- Verify the observed identity and account before showing the removal dialog and again before removal, even for an unbound journal. Removal grants no upload consent. Confirmed removal writes a pending marker in the private default zone, deletes the journal zone, verifies absence and marks removal complete. Pending or older unverified markers block sync until removal is confirmed again. A new completion stops sync, preserves local revisions and deletions, and requires explicit re-enablement before merging with a restored copy.
- If the zone disappears or its generation changes outside Pour Time, pause through relaunch. Recover iCloud Journal in Settings rechecks identity and removal status before resetting transport progress. Reconcile all local values and deletion markers at their existing revisions against a full download before uploading.
- Clear All and End & Save check the displayed session ID when saving. Editing or deleting a drink also checks the original entry in that session. A conflict reloads the log without recording a change.

### Release checks

Before release, associate the app ID with `iCloud.com.ZackWilson.BetterBAC` and provision the iCloud capabilities in `BetterBAC.entitlements`. Cloud Documents allows the iCloud Drive availability check. Journal data uses only CloudKit's private database. Deploy the `JournalItem` record type with `modelVersion` (Int64), `payload` (Bytes) and `asset` (Asset) fields. The original zone is `PourTimeJournal`. Restored zones append the completed removal UUID so delayed operations cannot affect a replacement. Zone changes need no query indexes. Review the updated privacy policy and disclosures before publishing.

For device verification, use two signed devices with the same test Apple Account. Migrate an existing log, interrupt a large upload, then relaunch. Compare active drinks, named sessions, charts, photo and target on a fresh install. Edit offline on both devices, reconnect, and check for duplicates and orphaned drinks after deletion. Verify sign-out, Drive disabled, account changes, retry, toggling and explicit removal with disposable data. Foreground pulls run on activation and every minute. Background App Refresh timing is up to iOS.

## Release Pour Time to TestFlight

Before dispatch, complete the release checks above and check the latest released version in App Store Connect. After an App Store release, the next TestFlight upload must use a higher marketing version. A higher build number alone is insufficient.

Open **Actions → Release Pour Time to TestFlight → Run workflow** and select `main`. Pour Time 3.1 is already released, so set `marketing_version` to **`3.2`** for the next upload. This optional input overrides both the app and Live Activity versions during archive without changing the project. Leave it blank only when the project version is open for uploads.

Confirm **Run workflow**, then check **App Store Connect → TestFlight** for processing and tester availability. Only manual runs from `main` can upload through this workflow.

The workflow needs three repository Actions secrets. Set `ASC_API_KEY_P8` to the complete multiline PEM from the .p8 file, `ASC_KEY_ID` to its key ID and `ASC_ISSUER_ID` to the team issuer ID. The key needs access to automatic signing and App Store Connect uploads for the project’s team. The branch check applies only to this release job. Other workflows can still reference repository secrets.

Xcode exports with production CloudKit and uses build 13 plus the workflow run number for both the app and Live Activity. Only one release runs at a time. Wait for it to finish, then start a new run for a new build number. A rerun reuses the original number.

## Barcode logging

In Add Drink, choose Scan Barcode and point the camera at one UPC-A, EAN-8, or EAN-13 label. You can also type the digits. For a new code, check the type, enter the amount you drank and the label ABV, then save. Repeat scans immediately log the most recent matching serving from your active or saved sessions. Tap the entry to correct it. Deleting every matching entry removes the association.

Pour Time reads barcodes on device and stores the code with the drink. It does not save camera images or contact a product database.

## Session Live Activity

On iPhone, the first logged drink starts a Live Activity when iOS allows it. Count includes every entry, including 0% drinks. Set or remove a personal pace target under Profile → Settings.

iOS runs the elapsed timer on the Lock Screen. Pour Time updates pace on log changes, every minute in the foreground, and when leaving the app. It requests Background App Refresh when the rounded pace is due to change. Delivery is discretionary. A clock in the compact Island and an “As of” time in the full view flag stale readings. No push service is used. iOS limits Live Activities to eight active hours and may remove them on termination or restart. Reopening Pour Time reconciles the saved session with any surviving activity.

For device verification, log a drink, edit its time, add a 0% drink and change the target. Check light and dark Lock Screens, compact and expanded Island, and minimal Island alongside another activity. Lock the phone past the first pace change, then reopen and verify there is one activity. Check deletion of the last entry, Clear All, End & Save, an eight-hour split, relaunch after restart, and Live Activities disabled in iOS Settings.

The UI adapts to compact and regular horizontal size classes, with a single column at accessibility text sizes. Duo development requires Xcode 27.1 or later for its native toolbar placement and simulator. See [adaptive-layout validation and screenshots](AppStore/QA/Duo/Validation.md) for build instructions, DEBUG fixtures, completed checks, and remaining manual checks. The deployment target remains iOS 17.6 and distribution remains iPhone only.

App Store metadata, review notes, privacy audit, policy source, and remaining release requirements are in AppStore/. Google Mobile Ads and its existing UMP dependency handle advertising consent; SDK setup in the AdMob account and physical-device StoreKit testing must be verified before submission.
