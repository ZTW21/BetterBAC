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

Sync starts automatically after the introduction when iCloud and iCloud Drive are available. Profile → Settings shows progress, last sync time, retry, and a per-device switch. Turning it off preserves both copies. Confirming removal deletes the dedicated private zone and leaves the local journal intact. Re-enabling can upload that copy again. A different Apple Account cannot sync the original account's local journal.

Session headers, individual drinks, the optional profile and the pace target sync independently. Graphs are calculated from the same timestamps and drinks on each device. Introduction acceptance, ad consent, purchases, Live Activity state and sync controls stay device-specific. The latest edit time wins per record, with a UUID tie-breaker. Unversioned local data yields to existing cloud records. Deletion markers prevent older copies from restoring records. When two devices start different logs offline, the log with the latest drink stays open and the other is saved to history.

Before release, associate the app ID with `iCloud.com.ZackWilson.BetterBAC` and provision the iCloud capabilities in `BetterBAC.entitlements`. Cloud Documents allows the iCloud Drive availability check. Journal data uses only CloudKit's private database. Deploy the `JournalItem` record type with `modelVersion` (Int64), `payload` (Bytes) and `asset` (Asset) fields. The app creates the `PourTimeJournal` zone and reads zone changes without query indexes. Review the updated privacy policy and disclosures before publishing.

For device verification, use two signed devices with the same test Apple Account. Migrate an existing log, interrupt a large upload, then relaunch. Compare active drinks, named sessions, charts, photo and target on a fresh install. Edit offline on both devices, reconnect, and check for duplicates and orphaned drinks after deletion. Verify sign-out, Drive disabled, account changes, retry, toggling and explicit removal with disposable data. Foreground pulls run on activation and every minute. Background App Refresh timing is up to iOS.

## Session Live Activity

On iPhone, the first logged drink starts a Live Activity when iOS allows it. Count includes every entry, including 0% drinks. Set or remove a personal pace target under Profile → Settings.

iOS runs the elapsed timer on the Lock Screen. Pour Time updates pace on log changes, every minute in the foreground, and when leaving the app. It requests Background App Refresh when the rounded pace is due to change. Delivery is discretionary. A clock in the compact Island and an “As of” time in the full view flag stale readings. No push service is used. iOS limits Live Activities to eight active hours and may remove them on termination or restart. Reopening Pour Time reconciles the saved session with any surviving activity.

For device verification, log a drink, edit its time, add a 0% drink and change the target. Check light and dark Lock Screens, compact and expanded Island, and minimal Island alongside another activity. Lock the phone past the first pace change, then reopen and verify there is one activity. Check deletion of the last entry, Clear All, End & Save, an eight-hour split, relaunch after restart, and Live Activities disabled in iOS Settings.

The UI adapts to compact and regular horizontal size classes, with a single column at accessibility text sizes. Duo development requires Xcode 27.1 or later for its native toolbar placement and simulator. See [adaptive-layout validation and screenshots](AppStore/QA/Duo/Validation.md) for build instructions, DEBUG fixtures, completed checks, and remaining manual checks. The deployment target remains iOS 17.6 and distribution remains iPhone only.

App Store metadata, review notes, privacy audit, policy source, and remaining release requirements are in AppStore/. Google Mobile Ads and its existing UMP dependency handle advertising consent; SDK setup in the AdMob account and physical-device StoreKit testing must be verified before submission.
