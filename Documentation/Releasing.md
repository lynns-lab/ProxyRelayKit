# Release ProxyRelay

[Publish Release](https://github.com/lynns-lab/ProxyRelayKit/actions/workflows/release.yml)
builds the Mac app from `main` and publishes the approved GitHub draft after
CI, signing and notarization succeed. All jobs run on the self-hosted
`xcode-runnerkit-public` VMs.

## Check the DMG locally

Use Xcode 27.3 and Python 3.10 or later on an Apple silicon Mac. Run these
commands from the repository root.

```sh
python3 -m venv .build/release-tools
source .build/release-tools/bin/activate
python3 -m pip install -r scripts/release-requirements.txt
python3 -m unittest discover -s scripts/tests -v
scripts/build-release.sh --version v0.0.0-validation
scripts/package-release.sh --version v0.0.0-validation
```

Open `release/ProxyRelay_0.0.0-validation.dmg` to check the app and the
Applications link. This build uses an ad hoc signature. Distribute only
the notarized DMG from GitHub Releases.

## Verify signing without publishing

Run **Publish Release** on `main` with **verify_only** selected and a label
such as `v0.0.0-signing-check`. Approve the `release-signing` deployment
when prompted. The workflow checks the signed app and DMG with Gatekeeper
and records the signing receipts. It leaves tags and releases unchanged.

The signing job uses the environment's `APPLE_TEAM_ID` and the XcodeHomeCloud
manager. The manager must have the Developer ID and notarization credentials
for that team and allow the GitHub actor to sign. Private keys stay on the
manager.

## Publish a version

1. Review the release notes, version and full commit SHA at the tip of `main`.
   Save the approved notes in a Markdown file. Authenticate `gh` with access
   to releases and Actions.
2. Run the following command with the approved values. Add `--prerelease`
   for a prerelease such as `v1.2.3-beta.1`.

   ```sh
   python3 scripts/prepare_release.py start \
     --repo lynns-lab/ProxyRelayKit \
     --version v1.2.3 \
     --source-sha "$APPROVED_SHA" \
     --notes-file "$NOTES_FILE"
   ```

3. Review the draft and the commit in the workflow run, then approve
   `release-signing`. The workflow publishes the same draft with
   `ProxyRelay_1.2.3.dmg`, `release-info.json` and `SHA256SUMS`. To verify
   the downloads, run `shasum -a 256 -c SHA256SUMS` in their directory.

The command creates or reuses a draft and passes its ID and the approved
commit to the workflow. The workflow checks both, then creates or verifies the tag
before the build and tests. The tag remains available if a later job fails.

If dispatch fails, check Actions for an existing run before retrying. If an
upload fails, rerun the failed job in the original run to reuse its signed
files. The workflow replaces empty, unfinished uploads and refuses to
overwrite a completed file with a different checksum.
