Added a shared BetterBAC scheme and iOS CI to run Pour Time’s core tests and simulator build on main pushes and same-repository PRs while keeping fork PRs off the self-hosted Mac.
Moved Pour Time’s SwiftPM tests and iPhone simulator build to GitHub’s standard xcode-27 runner so pushes and PRs, including forks, can run without a personal Mac at no charge because the repository is public.
Added a local Live Activity and optional pace target so open Pour Time sessions show drink count, elapsed time and average pace on the Lock Screen and Dynamic Island, with stale readings marked when iOS delays refresh.
Added on-device barcode scanning to Pour Time so repeat scans log the latest matching serving from local drink history without guessing quantities or sending codes to a product service.
Pour Time uses account-bound private CloudKit sync with per-record revisions, derived session views and verified zone removal so offline edits survive migration and recovery without silently restoring a removed journal.
Added a device-local metric/imperial units toggle in Pour Time Settings so drink entry, common servings and active and saved drink details can use milliliters or US fluid ounces while preserving stored volumes and US standard drink calculations.
TestFlight builds move to Xcode Cloud, with no signing secrets in GitHub.
Set ITSAppUsesNonExemptEncryption to false in Pour Time’s shared app plist so Xcode Cloud builds include the export compliance answer for TestFlight.
