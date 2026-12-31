# Pourtime

An iOS drink journal with timestamped entries, live average drinking pace, and past-hour intake. It describes consumption history and does not estimate BAC, impairment, or sober time.

- Average pace: US standard drinks / elapsed hours since the first entry, using a disclosed five-minute minimum.
- Past-hour intake: entries in (now − 60 minutes, now]. One US standard drink = 14 g alcohol.
- Active entries support consumption-time editing, deletion, custom volume/ABV, and 0% ABV.
- End & Save archives a session. A next chronological entry after an eight-hour gap starts another log; this is organizational only.
- Optional name/photo, locally stored records, migration of legacy drink history, and the existing Remove Ads entitlement.

Open BetterBAC.xcodeproj to build the iOS app (deployment target iOS 17.6). The product/bundle identifier remains unchanged for existing users.

Run core regression tests with `swift test --scratch-path /tmp/PourtimeCoreTests`. These compile the same calculation, persistence, and session-management sources as the iOS app; they use isolated UserDefaults suites.

## Barcode logging

In Add Drink, choose Scan Barcode and point the camera at one UPC-A, EAN-8, or EAN-13 label. You can also type the digits. For a new code, check the type, enter the amount you drank and the label ABV, then save. Repeat scans immediately log the most recent matching serving from your active or saved sessions. Tap the entry to correct it. Deleting every matching entry removes the association.

Pour Time reads barcodes on device and stores the code with the drink. It does not save camera images or contact a product database.

## Session Live Activity

On iPhone, the first logged drink starts a Live Activity when iOS allows it. Count includes every entry, including 0% drinks. Set or remove a personal pace target under Profile → Settings. The target stays on this device.

iOS runs the elapsed timer on the Lock Screen. Pour Time updates pace on log changes, every minute in the foreground, and when leaving the app. It requests Background App Refresh when the rounded pace is due to change. Delivery is discretionary. A clock in the compact Island and an “As of” time in the full view flag stale readings. No push service is used. iOS limits Live Activities to eight active hours and may remove them on termination or restart. Reopening Pour Time reconciles the saved session with any surviving activity.

For device verification, log a drink, edit its time, add a 0% drink and change the target. Check light and dark Lock Screens, compact and expanded Island, and minimal Island alongside another activity. Lock the phone past the first pace change, then reopen and verify there is one activity. Check deletion of the last entry, Clear All, End & Save, an eight-hour split, relaunch after restart, and Live Activities disabled in iOS Settings.

The UI adapts to compact and regular horizontal size classes, with a single column at accessibility text sizes. Duo development requires Xcode 27.1 or later for its native toolbar placement and simulator. See [adaptive-layout validation and screenshots](AppStore/QA/Duo/Validation.md) for build instructions, DEBUG fixtures, completed checks, and remaining manual checks. The deployment target remains iOS 17.6 and distribution remains iPhone only.

App Store metadata, review notes, privacy audit, policy source, and remaining release requirements are in AppStore/. Google Mobile Ads and its existing UMP dependency handle advertising consent; SDK setup in the AdMob account and physical-device StoreKit testing must be verified before submission.
