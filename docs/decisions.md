Added a shared BetterBAC scheme and iOS CI to run Pour Time’s core tests and simulator build on main pushes and same-repository PRs while keeping fork PRs off the self-hosted Mac.
Moved Pour Time’s SwiftPM tests and iPhone simulator build to GitHub’s standard xcode-27 runner so pushes and PRs, including forks, can run without a personal Mac at no charge because the repository is public.
