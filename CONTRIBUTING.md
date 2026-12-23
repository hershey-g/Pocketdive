# Contributing to Pairhop

[How it works](ARCHITECTURE.md) · [Privacy](PRIVACY.md) · [Report a vulnerability privately](SECURITY.md)

[Fork Pairhop](https://github.com/hershey-g/Pocketdive/fork), clone your fork and branch from `main`. Open a [pull request](https://github.com/hershey-g/Pocketdive/compare) against `hershey-g/Pocketdive:main` when you’re ready. You can also [try the source ZIP](HANDOFF.md#1-get-a-working-tree) without a GitHub account.

For bugs or feature requests, [open an issue](https://github.com/hershey-g/Pocketdive/issues/new/choose) with a synthetic example. For security concerns, [report privately](SECURITY.md).

Pick a small change. Explain the problem, what you changed and how you verified it. For a design that changes device access, describe when the user grants and revokes it before writing code.

## Try the browser on its own

Use Node 22.13 or a newer supported LTS and npm. From the project root, run the following commands.

```sh
cd Web
npm ci --ignore-scripts
npm run build
npm run dev -- --host 127.0.0.1 --strictPort
```

Open [localhost](http://127.0.0.1:5173/) to inspect the UI. Vite runs the local pairing endpoint. No deployment, signing identity or TURN credentials are needed. Keep the server on loopback. The production Mac menu uses its own trusted origin, so use the synthetic helper for local integration tests.

## Check the Mac and browser together

Use an Apple silicon Mac with macOS 14 or later, the Command Line Tools, Go 1.26.12 or newer and Python 3.9 or newer. Only the optional native iPhone app needs full Xcode. Leave the dev server running, then open a second terminal at the repository root.

```sh
mkdir -p .build
(cd Host && go mod download && go mod verify && go test -race ./... && go vet ./...)
(cd Host && go build -trimpath -o ../.build/pocketdive-host .)
xcrun swiftc -typecheck -target arm64-apple-macos14 Mac/*.swift
(cd Web && npx --no-install playwright install chromium webkit)
(cd Web && node tests/isolation.mjs && REJECT=wrong npm run test:menu)
(cd Web && ISOLATION=1 REJOIN=1 HANDOFF=1 npm run test:menu)
```

The tests use synthetic media and isolated browser profiles. Keep real sessions and audio settings untouched. See the [full browser matrix](Web/README.md#develop-and-verify) for voice, camera, timeout and revocation checks. The [Mac build guide](HANDOFF.md#2-build-without-sharing-the-mac) covers the menu app self-test and the optional iPhone build.

## Before opening a pull request

Run the checks relevant to your changes. From a Git checkout, use the following to check notices and the committed source. The source check reads HEAD. Commit intended changes first and review the whole diff against the base branch.

```sh
python3 scripts/notices.py
git diff --check
git status --short
python3 -m unittest discover -s scripts
python3 scripts/source.py
```

- Keep code review respectful and focused on the work. Include the steps you tested and separate simulations from real devices. Add a rejection test for any change to authorization.
- Use sample data. Omit real pairing links, QR images, verification codes, credentials, personal media and raw logs. Review the name and email in your commits before pushing. GitHub offers a [private commit email](https://docs.github.com/en/account-and-profile/how-tos/email-preferences/setting-your-commit-email-address).
- Keep signing profiles, vendor packages, build output and service credentials outside Git. Use your own signing team. Explain new network requests and how they affect privacy.
- By contributing, you agree to license your work under [GPL-3.0-only](LICENSE). Include only material you have the right to contribute. Review dependency licenses and commit regenerated notices with dependency changes.
