# Release checklist

## Prepare source for review

Source publication, web deployment and distributing a signed Mac app are separate decisions. The checks below only create local files. Get owner approval for each publication.

Pairhop uses [GPL-3.0-only](LICENSE). Keep the version and SPDX identifier consistent in first-party source, web metadata and documentation. Check the app bundles and web build for the full license. Preserve the [host](ThirdParty.txt) and [web](Web/public/third-party.txt) notices. Review new artwork and dependencies for redistribution rights. Read the [audio publisher’s licensing notes](https://github.com/ExistentialAudio/BlackHole#license) before changing how the optional driver is obtained.

1. Run the [contributor checks](CONTRIBUTING.md), regenerate notices and confirm a clean checkout at the reviewed commit. Use a fresh fetch of all branches and tags for the history scan. Review additional pull request refs separately.
2. Run the following from that checkout with [Gitleaks](https://github.com/gitleaks/gitleaks) installed. Keep scan output private. Investigate any finding and revoke exposed credentials before proceeding.

```sh
gitleaks git . --log-opts='--all --full-history' --redact=100
review=$(mktemp -d)
python3 scripts/source.py --output "$review/Pocketdive-source.zip"
(cd "$review" && shasum -a 256 Pocketdive-source.zip > SHA256SUMS.txt)
unzip -q "$review/Pocketdive-source.zip" -d "$review"
gitleaks dir "$review/Pocketdive" --redact=100
```

3. Inspect the extracted files and images for real invitations, screenshots and personal data. Build from the extracted folder. The exporter reads committed Git objects, checks Pairhop pairing formats and license metadata, and omits history. Automated scans cannot establish that all content is safe to publish.
4. Review author and committer identities, commit messages, branches, tags, issues, pull requests, attachments and Actions logs before any [visibility change](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/managing-repository-settings/setting-repository-visibility). If history needs to stay private, keep the original repository private and use the reviewed tree for a new initial commit with contributor credit. Extracting a ZIP into an existing repository does not remove its history.

## Stage a website with public source

Use a clean Git checkout. The following commands create a new Web folder from the checked commit. The public source ZIP and checksum come from the same files as the website. No Git metadata, local settings or Mac binaries are included.

```sh
stage=$(mktemp -d)
python3 scripts/source.py --stage-web "$stage/site"
(cd "$stage/site/Web/public/source" && shasum -a 256 -c SHA256SUMS.txt)
```

Before deploying, complete the source review above and compare its ZIP with the staged archive. Deploy only `$stage/site/Web`. Check the anonymous source download, checksum and security instructions on the production domain. Repeat for every website update. See [Web deployment](Web/README.md#deploy).

## Check the public repository

- Confirm that [GitHub](https://github.com/hershey-g/Pocketdive), the link on [pocketdive.ai](https://pocketdive.ai/) and the installation instructions point to the same project. Verify an anonymous clone and compare its license with the source ZIP.
- Check [private reporting](SECURITY.md), secret scanning and branch protections. Keep fork workflows read-only and keep deployment credentials and metered TURN access out of preview builds.
- Verify a change to the public website against a clean checkout. Publish the reviewed ZIP with that site so visitors can get the matching source even while development continues.

## Prepare a Mac download privately

Use a clean checkout on an Apple silicon Mac. Run the [Web test matrix](Web/README.md#develop-and-verify) and the [source review](#prepare-source-for-review) first. Choose an empty location outside the checkout for each build.

```sh
review=$(mktemp -d)
python3 scripts/prepare_mac.py --rehearse "$review/local"
(cd "$review/local" && shasum -a 256 -c SHA256SUMS.txt)
(cd Web && npm run test:download)
```

The rehearsal produces a development-only ZIP, the corresponding source and checksums. Never give the development ZIP to end users. The browser test uses disposable sample files on localhost.

### Apple signing and notarization

Use an approved [Developer ID Application identity](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/) and its private key in Keychain. Verify availability with `security find-identity -v -p codesigning`. Configure an Apple notarization profile with `xcrun notarytool store-credentials Pocketdive` on the signing Mac. Use the interactive prompts. Keep credentials out of command arguments, Git, shells shared with others and CI logs.

When authorized to upload the signed binary to [Apple for notarization](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow), set `POCKETDIVE_SIGNER` to the full identity name and run the following in the same shell.

```sh
export POCKETDIVE_NOTARY_PROFILE=Pocketdive
python3 scripts/prepare_mac.py --notarize "$review/signed"
(cd "$review/signed/Web/downloads" && shasum -a 256 -c SHA256SUMS.txt)
(cd "$review/signed/Web/public/source" && shasum -a 256 -c SHA256SUMS.txt)
(cd Web && npm run test:download -- "$review/signed/Web")
```

The script builds from the source archive, verifies both signatures, the team, timestamps, hardened runtime and embedded notices, then submits the ZIP. After Apple accepts the build it staples the ticket to the app, repackages it and verifies the extracted download with `stapler`, `spctl` and `syspolicy_check`. The newly created `signed/Web` directory contains the Mac download and preserves the public source ZIP, checksum and security policy under `/source/`. Staging stops if the public ZIP differs from the source used to build the app. Neither command deploys, pushes, creates a tag or publishes a release.

### Before enabling downloads

- Use a clean Mac to download the ZIP from a private test location, open it with Finder and verify first launch with normal Gatekeeper settings. Check the menu opens, the app can be moved to Applications, and the microphone install fetches the pinned package only after local approval.
- Test a physical iPhone over Wi-Fi and cellular. Check both orientations, all screens, camera, speech and Stop listening in Skydive, Mac lock and revocation. Verify screen-only setup on a fresh install. Document which networks work for unenrolled users. TURN remains limited to enrolled Macs.
- Once approved, deploy only the verified `signed/Web` tree and preserve the same source, ZIP, checksums and release notes. Test a clean download from the final domain. Ordinary builds from Git contain no downloads, so retain the approved download set when preparing later website updates.

## Hosting

Deploy only the Web tree. Review origin checks in Host/webvoice.go and Mac/PocketdiveMac.swift before changing domains. Keep the previous origin serving compatible clients. Do not forward private QR fragments between websites. Use independent keys and a separate TURN budget for your own deployment. The [Web guide](Web/README.md) covers enrollment and direct-only operation.
