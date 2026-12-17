# Agent instructions

- Never push directly to `main`. Work on a separate branch and open a pull request.
- Never bypass branch protections or rulesets, even with admin access.
- Before merging, wait for all checks on the latest PR commit to pass. If the
  [CI workflow](.github/workflows/ci.yml) hasn't reported `Build`, investigate
  before merging.
- For a new release version, bump `MARKETING_VERSION` in [project.yml](project.yml),
  run `xcodegen generate`, and include the generated project changes in the
  version-bump PR. Merge that PR before releasing. The Publish TestFlight
  workflow uses `agvtool` to set the build number to a UTC timestamp.
