# Releasing Nit

A release is a signed, notarized DMG in the public repo [`saisharan221/nit-releases`](https://github.com/saisharan221/nit-releases/releases). The source lives in `saisharan221/nit`.

This link always downloads the newest full release:

**https://github.com/saisharan221/nit-releases/releases/latest/download/Nit.dmg**

## Ship a release

Once setup is done, push a tag from an up-to-date `main`:

```sh
git tag v0.1.0 && git push origin v0.1.0
```

Or go to [Actions → Release macOS DMG](https://github.com/saisharan221/nit/actions/workflows/release.yml) → **Run workflow** and enter the version without the `v`.

GitHub runs the tests, then builds, signs, notarizes and publishes. If a test fails, nothing ships.

- A version with a hyphen, such as `v0.2.0-beta.1`, is published as a prerelease. Prereleases and drafts never change the download link above.
- A version can be published only once. To try again, delete the old release and its tag in `nit-releases`, or use the next number.
- Every run also keeps its DMG for 14 days under **Artifacts** on the run's page.

## Sai's setup (1 minute)

This token lets the workflow publish to `nit-releases`, and nothing else.

1. Open [New fine-grained token](https://github.com/settings/personal-access-tokens/new). Name it `nit-releases` and choose an expiry date. Publishing stops working on that date until you replace the token.
2. **Repository access** → **Only select repositories** → `saisharan221/nit-releases`.
3. **Permissions** → **Repository permissions** → **Contents** → **Read and write**. Generate the token and copy it.
4. Open [New secret](https://github.com/saisharan221/nit/settings/secrets/actions/new) in `nit`. Name it `RELEASES_REPO_TOKEN`, paste the token and save.
5. Invite your friend as a collaborator: on [`nit`](https://github.com/saisharan221/nit/settings/access) for Option A, or on both `nit` and [`nit-releases`](https://github.com/saisharan221/nit-releases/settings/access) for Option B.

## Friend's setup

Pick one:

- **Option A:** GitHub signs every release. Five minutes, once. Your certificate is stored as an encrypted GitHub secret, and anyone who can push to `nit` can run a workflow that signs with it.
- **Option B:** you sign on your own Mac. The certificate never leaves it, but you run every release yourself.

Both need a **Developer ID Application** certificate. In Keychain Access → **login** → **My Certificates**, look for `Developer ID Application: Your Name (TEAMID1234)` with a private key under it. If there isn't one, the Apple Developer account holder can create it in Xcode → **Settings** → **Accounts** → **Manage Certificates** → **+**.

### Option A: GitHub Actions

**1. Export the certificate.** In **My Certificates**, right-click the `Developer ID Application` certificate → **Export**. Save it as `nit-cert.p12` on your Desktop and set a strong password. Select only that one certificate.

**2. Create an API key.** In [App Store Connect → Users and Access → Integrations](https://appstoreconnect.apple.com/access/integrations/api), under **Team Keys**, click **+**. Name it `Nit notarization` and give it the **Developer** role. This needs an Account Holder or Admin, and it must be a team key, not an individual one. Download the `.p8` file; Apple lets you do that only once.

**3. Save five secrets** in `saisharan221/nit`:

| Secret | Value |
| --- | --- |
| `APPLE_CERT_P12_BASE64` | `base64 -i ~/Desktop/nit-cert.p12 \| pbcopy`, then paste |
| `APPLE_CERT_PASSWORD` | The password from step 1 |
| `APPLE_API_KEY_P8_BASE64` | `base64 -i ~/Downloads/AuthKey_XXXXXXXXXX.p8 \| pbcopy`, then paste |
| `APPLE_API_KEY_ID` | **Key ID**, next to the key in App Store Connect |
| `APPLE_API_ISSUER_ID` | **Issuer ID**, above the list of keys |

Paste them on the [New secret](https://github.com/saisharan221/nit/settings/secrets/actions/new) page. If GitHub doesn't show you that page, collaborators can set them from Terminal with the [GitHub CLI](https://cli.github.com) instead:

```sh
base64 -i ~/Desktop/nit-cert.p12 | gh secret set APPLE_CERT_P12_BASE64 --repo saisharan221/nit
base64 -i ~/Downloads/AuthKey_XXXXXXXXXX.p8 | gh secret set APPLE_API_KEY_P8_BASE64 --repo saisharan221/nit
# These three ask for the value:
gh secret set APPLE_CERT_PASSWORD --repo saisharan221/nit
gh secret set APPLE_API_KEY_ID --repo saisharan221/nit
gh secret set APPLE_API_ISSUER_ID --repo saisharan221/nit
```

Never send these by chat or email. The workflow finds your signing identity in the certificate, so there is nothing else to enter.

**4. Test without publishing.** On [Release macOS DMG](https://github.com/saisharan221/nit/actions/workflows/release.yml), click **Run workflow**, enter `0.1.0` and tick **dry_run**. Or:

```sh
gh workflow run release.yml --repo saisharan221/nit -f version=0.1.0 -f dry_run=true
```

When it's green, download the DMG from the run's **Artifacts** and open it. Then delete `nit-cert.p12` from your Desktop and keep the `.p8` somewhere safe.

### Option B: your own Mac

**Once:** create an [app-specific password](https://account.apple.com/account/manage), then save it in your Keychain. The command asks for it:

```sh
xcrun notarytool store-credentials nit --apple-id "you@example.com" --team-id "TEAMID1234"
```

**Every release**, from an up-to-date `main` of `nit`:

```sh
export VERSION=0.1.0

swift test &&
DEVELOPER_ID="Developer ID Application: Your Name (TEAMID1234)" NOTARY_PROFILE=nit ./scripts/notarize-dmg.sh &&
gh release create "v$VERSION" --repo saisharan221/nit-releases --title "Nit $VERSION" \
  --notes "Signed and notarized by Apple. Requires macOS 14 or later on Apple silicon." \
  "dist/Nit-$VERSION.dmg" dist/Nit.dmg dist/SHA256SUMS.txt
```

Add `--prerelease` for a beta. Don't push a `v…` tag to `nit` as well: that starts the GitHub Actions release.

## If something fails

- **Missing repository secrets:** the error lists the ones to add.
- **No valid Developer ID Application certificate:** the export had the wrong certificate, no private key, or an expired one. Export again from **My Certificates**.
- **Notarization says `Invalid`:** copy the submission `id` from the output and ask Apple why:

  ```sh
  xcrun notarytool log <id> --key AuthKey_XXXXXXXXXX.p8 --key-id <key-id> --issuer <issuer-id>
  # Option B:
  xcrun notarytool log <id> --keychain-profile nit
  ```

- **Publishing fails with 401 or 403:** `RELEASES_REPO_TOKEN` has expired or lacks access. Create a new one.

## Switch to Sai's own Apple Developer account

1. Follow Option A with Sai's account and replace all five `APPLE_*` secrets. `RELEASES_REPO_TOKEN` stays.
2. Do a dry run, then tag the next release.
3. Tell users in the release notes: macOS ties permissions to the signing team, so after this one update they must allow Nit again under **System Settings → Privacy & Security** for **Screen Recording** and **Accessibility**. If Nit is already listed but doesn't work, remove it with **−** and add it again. Later updates keep the permissions.

Your friend can then delete the API key in App Store Connect. They shouldn't revoke the certificate: that can stop already downloaded copies of Nit from opening.
