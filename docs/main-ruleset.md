# Proposed branch ruleset for main

This proposal for [issue #38](https://github.com/JeffSteinbok/jeffopolydeal-ios/issues/38)
has not been applied. Jeff needs to choose the admin bypass policy before activation.

| Setting | Proposed value |
| --- | --- |
| Target | Only `refs/heads/main` |
| Require a pull request before merging | Enabled, with zero required approvals |
| Require status checks to pass | `Build` from GitHub Actions (app ID `15368`) |
| Block force pushes | Enabled |
| Restrict deletions | Enabled |
| Bypass list | Repository administrators only, **For pull requests only** |

The [CI workflow](../.github/workflows/ci.yml) reports the check as
[`Build` on PR #41](https://github.com/JeffSteinbok/jeffopolydeal-ios/actions/runs/49964620290/job/154009397513).
Use that job name as the required context. The proposal adds no reviewer
quota or requirement to update the branch before merging.

## Admin bypass decision

The issue checklist asks for [PR-only bypass](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/creating-rulesets-for-a-repository).
With the proposed setting, admins must open a PR but can merge it even if
`Build` fails. They cannot use this exception to push directly to `main`.

The issue title asks for **no admin bypass**. To follow the title, leave the
bypass list empty so admins must also satisfy the required check.

Under either policy, [agents](../AGENTS.md) must never bypass protections
and must wait for all checks to pass.
