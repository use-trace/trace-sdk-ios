# Trace iOS SDK

The iOS SDK for Trace (usetrace.io). The server side lives in `use-trace/trace`: ingest in `apps/api/src/tim/`,
and Apple's postbacks in `apps/api/src/attribution-postbacks/`. The design is `docs/plans/APP_TRACKING.md` there.

**Read `.claude/rules/app-tracking.md` in the `trace` repository before writing code here.** It holds the decisions
this SDK must obey, and it is kept current. What follows is the subset that binds this repository.

## Pull requests are reviewed by the shared review loop

Every pull request is reviewed by use-trace/trace's review loop after CI passes: a reviewer reads the change against this
file and the rules, and a fixer can push fixes. The ruleset requires `review-gate`, so nothing merges until the loop has
approved it. Add `hold` to keep a pull request back.

## Working rules

- British English in comments, documentation and commit messages. No em dashes or en dashes anywhere.
- Direct, plain copy. No marketing language.
- A bug fix ships with a failing test first.
- Never push to `main`. Branch, commit, open a pull request. A green pull request merges itself
  (`.github/workflows/auto-merge.yml`); the `hold` label keeps it back.

## What iOS can and cannot do

- **No install referrer exists on iOS.** A first open always reaches Trace as direct, and that is correct. The
  campaign comes from Apple's postback, separately, a day or more later, at campaign level, with no identity.
- **Apple sends no postback unless the app updates its conversion value at least once**, within 60 days of the
  install. Registering the install is the most important thing this SDK does, and on a consent gated site it waits
  for a yes, so Apple reports only the people who said yes there.

## Opens and screens (0.4.0, decided with Dom on 19 October 2026)

The SDK records two more things, replacing the old "no screen views, no session tracking" line for these two only:
`APP_OPEN` (launch, a return after 30 minutes away, and each link passed to `Trace.handleOpen`) and `SCREEN_VIEW`
(UIKit `viewDidAppear`, swizzled once, and `Trace.screen`). Taps and any other automatic capture stay out: they can
record personal text and widen what the stores' forms must declare.

- **Only the campaign of an opening link leaves the device**: scheme, host, port and path, and of the query only the
  `utm_*` and the click ids named in `OpenLink.campaignParameters`. No other parameter, no fragment, no user name or
  password, filtered on the device before anything is held. `tref` goes as `journey_ref`. Widening that list changes
  the stores' declarations, so it needs the same care as a new field.
- **Only a screen's name, never anything on it.** Containers and Apple's classes are not screens.
- Both are held for consent like every event, and the held queue never drops the first open to make room.
- The hook and the foreground observer store and send nothing themselves.
- `everyFieldThatLeavesTheDeviceIsOneTheStoreDeclarationsName` lists the new fields.

## Not negotiable

- No advertising identifier. Never import `AdSupport` or `AppTrackingTransparency`.
- No hashed email or customer id, and no `identify`. Decided 11 September 2026.
- **The install id lives in a file in Application Support, excluded from backup. Never the Keychain**: Keychain items
  survive the app being deleted on iOS, so an id there would outlive an uninstall.
- A visitor identity never appears in a log line.
- **No identifier is written to the device before consent** (decided 6 October 2026, before the first release).
  Before an answer the first open and every conversion are held in memory only and no install id exists. A grant
  writes `install_id`, and `first_open_sent` once the first open has been sent. A refusal writes no identifier and
  sends no identifier: with no install id it is reported once, anonymously, with `first_answer` true, so the server
  can count each install's answer once (README, "Counting each answer once"). That it was counted is an empty
  `answer_reported` file, written after the server took the answer, never before one. The
  consent answer is not stored at all: the host app keeps it and passes it on every launch. A process killed before
  an answer loses what was held, and the next launch records a first open again; that cost was accepted.
- **Apple hears nothing before consent on a consent gated site** (the legal adviser's answer, decided by Dom on
  8 October 2026, replacing the pre consent exception of 6 and 7 October). Registering with SKAdNetwork and
  AdAttributionKit and writing the two Apple files are storage on the device under PECR regulation 6 and ePrivacy
  article 5(3), whatever they hold, and no exemption applies. The SDK follows the site's region like the website tag:
  it asks `GET /v1/snippet-config?key=` for `consent_gated` at launch, keeps only a "not gated" answer
  (`site_not_consent_gated`), and treats no answer as gated. Gated (UK and EU, or no region): registration, both
  files and every value update wait for a grant. Not gated (US, Other): they run unless the person refused, from the
  end of a five second grace period after `initialise` (`TraceClient.grace`). Its end is queued behind every call the
  app made before it, so a refusal passed within it comes first, whatever the network does; never make that ordering
  depend on how fast a request returns. A refusal after it stops updates and removes the files, and Apple keeps the
  registration, which an opt out site allows.
  `install_registered` is an empty file so a later launch does not register again and reset the value;
  `conversion_value` is the schema's record (registration time, window, whether it converted, its revenue, whether
  the host app owns the value), never sent anywhere.
- **A conversion value is set only for someone who has not said no, and on a gated site only after a yes.** A refusal
  or a withdrawal stops every update and removes both Apple files, in every region; a later grant registers again.
  Conversions made before a grant in the same launch are applied when it comes; nothing made while the answer is no
  is kept. Do not set a value from anyone who refused, and do not write either Apple file before a grant on a gated
  site.

## The conversion value schema

One schema Trace defines, the same for every app, versioned (decision 8 there). `ConversionValueSchema` in
`ConversionValue.swift` is this side; `apps/api/src/app-reports/conversion-value-schema.ts` in `use-trace/trace` is
the server's, which reads Apple's postbacks by it. Both pass `Tests/TraceSDKTests/conversion-value-vectors.json`, and
the two copies of that file must stay byte for byte the same. A postback does not say which schema produced it, so
version 1 is never edited: a change is a new version, released on a date the server records.

## Lessons from the Android SDK, already paid for

- `/v1/event` answers 202 and `/v1/consent` 201, so success is not a 200 only.
- Success is not any 2xx either: a send is delivered only when the body is the API's own answer, `"accepted": true`
  for an event and a boolean `cookie_set` for consent. A 2xx without it is a wrong address (the dashboard answers a
  POST with a web page and a 200, which lost every event from 0.1.0 on 7 October 2026): not delivered, not retried,
  and logged once per launch even with logging off. A 401 or 403 (a wrong or revoked api key) is the same kind
  of wrong configuration. A first open sent with a wrong configuration is not marked sent, so the next launch sends
  it again and the install is reported once the configuration is fixed. Any other failure still marks
  it sent: the server may have taken it.
- Never retry a 4xx.
- On a consent grant, send the consent call before the held events, with the install id in it.
- Stamp flushed events `GRANTED`, not the `UNKNOWN` they were recorded under, or the server quarantines them.
- Reporting a refusal reads the id without creating one.
- Send a non-empty user agent, or the server treats the event as a bot.

## Building

Needs full Xcode with its licence accepted. The core tests run with `swift test`; the iOS build runs with
`xcodebuild` against the simulator.

CI also checks the rules above (`scripts/check-privacy.sh`) and the public API (`scripts/check-api.sh`, against
`api/TraceSDK.swiftinterface`). After a deliberate change to anything public, run `scripts/check-api.sh --update`
and commit the file with the change.

`.github/workflows/newest-xcode.yml` runs the tests every Monday on `macos-latest` with the newest released Xcode
there, and on the newest Xcode beta (allowed to fail, reported in the run's summary). It is the one workflow allowed
a `-latest` runner: the house job in `ci.yml` exempts that file by name, and nothing else. A failure of the newest
Xcode run opens one `incident` issue titled "Newest Xcode run is failing" and alerts, through a copy of the
monorepo's shared recorder (a public repository cannot call a workflow in a private one); the next pass closes it.
The beta job names its image by hand (`xcode-27` in October 2026); move it to the next image when GitHub announces
one.

**The privacy manifest is a statement every customer's app makes to Apple.** `Sources/TraceSDK/PrivacyInfo.xcprivacy`
and the README's "What to declare to the stores" say what leaves the device. Sending a new field, or using a required
reason API, changes both, in the same pull request. `scripts/check-privacy-manifest.py` (in the `privacy` job) fails
on an undeclared required reason API, a value Apple does not list, or a package built without the manifest, and
`everyFieldThatLeavesTheDeviceIsOneTheStoreDeclarationsName` fails on a new field.

## Releasing

The version is `TraceSDKVersion.current` in `Sources/TraceSDK/Version.swift`, and the README's package line has to
match it (`scripts/version.sh`). Swift Package Manager resolves the bare tag (`0.2.0`, no `v`), customers pin it, and
a tag is never moved, so a release needs a person: a pull request that changes the version waits in the `version`
job's "Waiting for release-approved" step until it carries `release-approved` (`.github/workflows/version.yml`).

`.github/workflows/release.yml` does the rest on the push to `main`. When the version has no tag and the merged pull
request carries `release-approved`, it tags the version at that commit, creates the GitHub release with the pull
request's title and body as its notes, then builds a throwaway package that depends on this repository by URL at
exactly that version (`scripts/resolve-check.sh`). A merged pull request without the label releases nothing and says
so. On every pull request the same workflow is a dry run that resolves and builds the pull request's own commit.

A bad release is fixed by a new patch version, never by moving a tag.
