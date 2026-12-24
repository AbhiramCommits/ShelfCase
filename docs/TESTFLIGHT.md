# Releasing to TestFlight

Not done yet: it needs a paid Apple Developer account. `scripts/release.sh --dry-run` prints the steps.

Once, with the account: create the app in App Store Connect with the bundle id `com.shelfcase.app`, and create an App
Store Connect API key.

```bash
export DEVELOPMENT_TEAM=...            # your team id
scripts/release.sh --bump build        # App Store Connect rejects a build number that was used before
scripts/release.sh                     # generate the project, archive, export

export ASC_KEY_ID=... ASC_ISSUER_ID=... ASC_KEY_PATH=...
scripts/release.sh --upload
```

The app only uses HTTPS, so `project.yml` declares `ITSAppUsesNonExemptEncryption: false`.
