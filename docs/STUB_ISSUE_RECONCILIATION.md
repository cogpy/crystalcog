# Stub issue reconciliation

`scripts/reconcile-stub-issues.js` closes an open `auto-priority` / `incomplete-stub` issue when the marker that produced it is no longer in the tree.

It is deliberately conservative:

- it only acts on **stable fingerprints** (`stub:<file>:<kind>:<hash>:<occurrence>`, introduced by #1358);
- legacy line-number fingerprints are skipped, because a marker that moved would otherwise look removed;
- issues with comments are skipped unless `--include-commented` is passed;
- the issue body must show that `scripts/generate-priority-issues.js` generated it;
- dry-run is the default, and `--apply` is required to comment and close;
- `--max-close` caps one run (default 25).

## Usage

```bash
# Show what would change
GITHUB_TOKEN=... node scripts/reconcile-stub-issues.js

# Close at most 10 stale stub issues
GITHUB_TOKEN=... node scripts/reconcile-stub-issues.js --apply --max-close 10

# Include issues that have comments
GITHUB_TOKEN=... node scripts/reconcile-stub-issues.js --apply --include-commented
```

The script runs `node scripts/generate-priority-issues.js --scan-only` for the current stable fingerprints, lists open issues labelled `auto-priority` and `incomplete-stub`, and reports counts by skip reason.

## Safety model

A missing fingerprint is not proof that a stub was resolved: the file may have been renamed, the marker text may have changed, or the issue may predate stable fingerprints. That is why legacy fingerprints and commented issues are excluded. The close comment names the fingerprint and the scanned commit, and the issue can be reopened if the marker still exists.

Once #1358 is merged and a nightly scan has produced stable-fingerprint issues, this script can run after the generator in the same workflow. It should stay opt-in (`--apply`) until a few dry runs have been reviewed.
