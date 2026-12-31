# Pourtime

An iOS drink journal with timestamped entries, live average drinking pace, past-hour intake and optional BAC estimates.

- Average pace: US standard drinks / elapsed hours since the first entry, using a disclosed five-minute minimum.
- Past-hour intake: entries in (now − 60 minutes, now]. One US standard drink = 14 g alcohol.
- Active entries support consumption-time editing, deletion, custom volume/ABV, and 0% ABV.
- End & Save archives a session. By default, the next chronological entry after an eight-hour gap starts another log.
- Optional name/photo, locally stored records, migration of legacy drink history, and the existing Remove Ads entitlement.

## Optional Live Activity

In Profile → Settings, enter a weight in kilograms and choose a Widmark factor to enable estimates. This also applies to the open log. Earlier profile values are never reused. Turning estimates off removes the inputs and keeps the log. The app estimates each drink’s contribution from grams of alcohol divided by body mass in grams and the distribution factor, multiplied by 100. It assumes instant absorption and subtracts 0.015 percentage points per hour down to zero. These estimates cannot establish sobriety or fitness to drive.

Home and the Live Activity share a graph of the last 12 alcoholic drinks and the projection to zero. All drinks contribute to the calculation. Color changes at 0.050% and 0.080% are visual cues only. The widget receives only the session ID, times and estimated values. iOS handles Live Activity authorization. Touch and hold the Dynamic Island to expand it. A tap opens the app.

The app refreshes on edits, every foreground minute, at estimated zero and on resume. iOS schedules background refresh opportunistically. If the next displayed BAC change is overdue, the Live Activity hides the estimate and shows a pending update. At estimated zero, the next refresh archives the session and ends the activity. A dismissed activity stays hidden for that session, even after relaunch. Force-quitting can prevent background execution until relaunch. No push service is used.

## Development

Open BetterBAC.xcodeproj to build the iOS app (deployment target iOS 17.6). The product/bundle identifier remains unchanged for existing users.

Run core regression tests with `swift test --scratch-path /tmp/PourtimeCoreTests`. These compile the same calculation, persistence, and session-management sources as the iOS app; they use isolated UserDefaults suites.

The UI adapts to compact and regular horizontal size classes, with a single column at accessibility text sizes. Duo development requires Xcode 27.1 or later for its native toolbar placement and simulator. See [adaptive-layout validation and screenshots](AppStore/QA/Duo/Validation.md) for build instructions, DEBUG fixtures, completed checks, and remaining manual checks. The deployment target remains iOS 17.6 and distribution remains iPhone only.

App Store metadata, review notes, privacy audit, policy source, and remaining release requirements are in AppStore/. Google Mobile Ads and its existing UMP dependency handle advertising consent; SDK setup in the AdMob account and physical-device StoreKit testing must be verified before submission.
