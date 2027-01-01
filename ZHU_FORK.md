# Omi Zhu fork

This repository is a personal fork of [BasedHardware/omi](https://github.com/BasedHardware/omi). Branch `zhu` carries the fork. Branch `main` stays identical to upstream `main` so it can be fast-forwarded. Do not merge `zhu` into `main`, and do not open a pull request to BasedHardware/omi.

## What `zhu` changes

- Android prod application id is `com.friend.ios.arm`, so this build installs beside the store app (`com.friend.ios`). The launcher label is **Omi Zhu**.
- The production web auth callback scheme is `omi-arm` (`AppEnvironmentProfile.production`, so the redirect is `omi-arm://auth/callback`). The prod Android intent filter registers that scheme. iOS still reads `AUTH_CALLBACK_SCHEME` from the Xcode config; `app/ios/Flutter/Base.xcconfig` defaults to `omi`, so an iOS build that should receive the callback needs that setting set to `omi-arm`.
- Offline recordings (pendant, SD card, sealed WAL files) upload to your own server, not to Omi. The phone's upload drain is still upstream's seal/custody pipeline. Its two send sites call `ArmOfflineUploader` instead of `SyncUploadGate` / `uploadLocalFilesV2`. `uploadLocalFilesV2` (`POST /v2/sync-local-files`) and `fetchSyncJobStatus` (`GET /v2/sync-local-files/{id}`) throw if anything else calls them. There is no fallback to Omi's upload.
- A row left `uploaded` by an older build is not resolved against Omi. The job poller is told the Omi job is missing, the new reconciler returns the file to `miss`, and the ARM drain uploads it. The phone copy is deleted only after sha256 confirmation, not when Omi would have marked the job complete.
- A recording is marked synced, and its copy is deleted from the phone, only after the server responds HTTP 200 with `stored: true` and a sha256 that matches the hash computed on the phone. Anything else stays on the phone and is retried on the next sync.
- Custom STT no longer disables offline auto-sync, and the custom-STT sync confirmation is skipped, because the audio does not go to Omi.
- Live custom-STT audio is sent on the bounded realtime path only when its host matches `ARM_UPLOAD_URL`. Batches are at most 30 seconds, one request is in flight, and the HTTP client is closed after 30 seconds so a timed-out upload does not keep the radio up. Opus packets are sent as `opus_frames` and a 400/415 falls back to WAV for that session. The same `seq` and `start_utc` are sent again on retry. The post URL is the custom-STT URL, not the offline upload URL. `ARM_UPLOAD_TOKEN`, when set, is the bearer token. Nothing in source hard-codes the host or the token.
- About two minutes of the newest realtime batches stay in memory. Older and failed batches are written to `arm_realtime_backlog` and uploaded one at a time only on Wi-Fi/Ethernet or while charging. A backlog file is deleted after that STT request returns HTTP 200. The disk cap is 24 hours or 500MB. These files are not sealed WAL recordings.
- Automatic bulk transfer (pendant/SD pull and sealed-file upload) waits for Wi-Fi/Ethernet or charging, so the transfer keep-alive is not held for a long cellular pull. A manual retry still uploads files already on the phone. That deferral does not change the seal/custody drain: a sealed file is still deleted only after HTTP 200 with `stored: true` and a matching sha256.
- Crashlytics mapping upload is disabled for this side-by-side build. Native libraries are stored compressed in the APK.

## Build-time defines

Pass both with `--dart-define`. If either value is empty, the uploader refuses and leaves the files on the phone.

- `ARM_UPLOAD_URL` — absolute URL of your offline-upload endpoint.
- `ARM_UPLOAD_TOKEN` — bearer token sent as `Authorization`. It is never logged.

```bash
flutter build apk --flavor prod \
  --dart-define=ARM_UPLOAD_URL=<your-upload-url> \
  --dart-define=ARM_UPLOAD_TOKEN=<your-token>
```

Do not commit the token, `.env` files, keystores, `google-services.json`, `key.properties`, or `local.properties`.

## Sync with upstream

Add the upstream remote once:

```bash
git remote add upstream https://github.com/BasedHardware/omi.git
```

Keep `main` a fast-forward of upstream, then merge that into the fork branch:

```bash
git fetch upstream
git checkout main
git merge --ff-only upstream/main
git checkout zhu
git merge upstream/main
```

Resolve conflicts on `zhu` so the upstream change and this fork both remain: application id `com.friend.ios.arm`, label Omi Zhu, `omi-arm` auth callback, and offline uploads only to your server after a matching sha256 confirmation. Re-apply the redirect on the current seal/upload drain (`LocalWalSyncImpl` batch and single-WAL sends). Do not restore the pre-seal upload code. Push `zhu` only. Fork `main` may be fast-forwarded to upstream `main` and pushed; do not merge `zhu` into it.

## Merges

### 2026-11-15 — upstream `d1fb900e5bbecdfbd28b395462b67585fa08effa`

Upstream `main` (`fix: seal pendant recordings again... (#25335)`) was 3603 commits ahead of `389a36a274` and fast-forwarded. Fork `main` was fast-forwarded to that commit and pushed.

`zhu` merged it with a merge commit. Git conflicts were only:

- `app/lib/services/wals/local_wal_sync.dart`
- `app/lib/backend/http/api/conversations.dart`

The new pipeline still seals recordings, batches them, and admits them through `LocalWalSyncImpl`. Pendant, SD, flash, and ring transfers still copy bytes onto the phone and register that phone file with the ledger; they do not upload it themselves. The batch drain and the single-WAL drain now call `ArmOfflineUploader`. A file is marked synced and `_deleteWal` removes the phone copy only when the ARM response is HTTP 200 with `stored: true` and a matching sha256. Unconfirmed files stay `miss` and are retried. Confirmed files are not given an Omi `jobId`, so they never enter the 202 reconciler. Omi transcript coverage and capture-commit receipts no longer mark a phone file synced, because that used to skip upload and later allow deletion. `onRecordingUploadAccepted` is not called from those drains: that callback posts `/v2/sync-capture-end` to Omi, which only means "Omi accepted the audio." Live socket streaming and live capture-end reporting are unchanged and do not send the sealed file bytes.

Auto-merged without dropping the fork: prod `applicationId` `com.friend.ios.arm`, launcher label `Omi Zhu`, compressed native libs, Crashlytics mapping upload disabled, `omi-arm` auth callback, custom STT no longer blocking offline auto-sync, and the custom-STT sync confirmation skipped. App version in `app/pubspec.yaml` after the merge: `1.0.543+992`.

The two realtime fixes (`71f211e7`, bounded uploads; `e3c26a7b`, disk backlog) were written against the pre-seal polling loop and did not apply onto this tree. They were re-implemented on the current `PurePollingSocket`, `TranscriptSocketServiceFactory`, and `SyncProvider` without restoring the old upload path. `LocalWalSyncImpl` still sends sealed files only through `ArmOfflineUploader`. `uploadLocalFilesV2` and `fetchSyncJobStatus` still throw. Live socket streaming to Omi is unchanged.

### 2026-12-01 — upstream `ec271251366b710cf3b3e97736321d508f06057f`

Upstream `main` (`Batch vendor overflow... (#26816)`) was 4942 commits ahead of `d1fb900e5b`. Fork `main` fast-forwarded to that commit and was pushed.

`zhu` merged it with a merge commit. Git conflicts were only:

- `app/lib/services/wals/local_wal_sync.dart`
- `app/lib/services/wals/capture_committed_custody.dart`

The phone drain is still upstream's seal/custody pipeline, including clock-recovery budget, refusal reservation, mobile-batch holds, and the receipt-wait experiment hooks. The two send sites call `ArmOfflineUploader` instead of `SyncUploadGate`. A file is marked synced and `_deleteWal` removes the phone copy only after HTTP 200 with `stored: true` and a matching sha256. Unconfirmed files stay `miss`. Confirmed files are not given an Omi `jobId`. `onRecordingUploadAccepted` is not called from those drains. Omi's sync rate limiter does not skip the ARM drain. Leftover `uploaded` rows are reported missing to the reconciler, so they return to `miss` and upload to ARM. Production does not open Omi's receipts-wait request; a test-injected fetcher still can. Capture-commit audits still run, but they do not mark a phone file synced. Transcript coverage does not release the phone copy either.

The ring pull no longer stays off for custom STT, and it waits for Wi-Fi/Ethernet or charging, same as pendant discover and sealed upload. Bounded realtime STT (`PurePollingSocket`, disk backlog, 30s batches) was untouched by upstream and stayed. `uploadLocalFilesV2` and `fetchSyncJobStatus` still throw. App version in `app/pubspec.yaml` after the merge: `1.0.543+992`.

### 2026-12-15 — upstream `1b25e9aa60162fab17fa26c7ebc111bc071fc844`

Upstream `main` (`Firestore: dispatch guarded composite pruning (SCA-9153) (#28594)`) was 6162 commits ahead of `ec27125136`. Fork `main` fast-forwarded to that commit and was pushed.

Four local commits (pendant mute/unmute haptic, stable haptic pulses, ARM transcripts on Home by date, ARM conversation cards on Home, detail and search) were applied with `git am` onto `768e622c43` before the merge. `zhu` then merged upstream with a merge commit. Git conflicts were:

- `app/android/app/build.gradle`
- `app/android/gradle.properties`
- `app/lib/backend/http/api/conversations.dart`
- `app/lib/pages/conversations/conversations_page.dart`
- `app/lib/providers/sync_provider.dart`
- `app/lib/services/capture/capture_controller.dart`
- `app/lib/services/sockets/pure_polling.dart`
- `app/lib/services/wals/capture_committed_custody.dart`
- `app/lib/services/wals/local_wal_sync.dart`

Prod `applicationId` stays `com.friend.ios.arm`, the launcher label stays Omi Zhu, native libs stay compressed, and Crashlytics mapping upload stays disabled. `android.newDsl=false` and `android.builtInKotlin=false` stayed with upstream's `klaviyoIncludeForms=false`. The auth callback scheme stays `omi-arm`.

The phone drain is still upstream's seal/custody pipeline. The batch drain and the single-WAL drain call `ArmOfflineUploader`. A file is marked synced and `_deleteWal` removes the phone copy only after HTTP 200 with `stored: true` and a matching sha256. Unconfirmed files stay `miss`. Confirmed files are not given an Omi `jobId`. `onRecordingUploadAccepted` is not called from those drains. Omi's sync rate limiter does not skip the ARM drain, and Omi's out-of-minutes fence does not skip it either. Leftover `uploaded` rows are reported missing to the reconciler. `uploadLocalFilesV2` and `fetchSyncJobStatus` still throw. Capture-commit audits still run, but they do not mark a phone file synced or record `serverAudio`. Transcript coverage does not release an uploadable phone copy. Custom STT does not disable offline auto-sync. Ring pull, device discover, and sealed upload still wait for Wi-Fi/Ethernet or charging.

Pendant mute haptic (3 short) and unmute haptic (1 short) stayed, including the stabilized pulse timing. ARM conversation cards, Home transcripts by date, the detail page, and local ARM search stayed on top of upstream's Home layout. Bounded realtime STT stayed beside upstream's polling retry and request-size cap. App version in `app/pubspec.yaml` after the merge: `1.0.543+992`.

### 2027-01-01 — upstream `ec3f58d3e5e26392ed0983e95c4f0742de13ca35`

Upstream `main` was 12251 commits ahead of `1b25e9aa60`. Fork `main` fast-forwarded to that commit and was pushed.

The unpushed compile fix for the stray brace in `PurePollingSocket.disconnect()` was committed on `zhu` first. `zhu` then merged upstream with a merge commit. Git conflicts were:

- `app/lib/pages/conversations/conversations_page.dart`
- `app/lib/pages/conversations/home/home_model.dart`
- `app/lib/services/capture/capture_controller.dart`
- `app/lib/services/capture/capture_coordinator.dart`
- `app/lib/services/sockets/pure_polling.dart`
- `app/lib/services/wals/capture_committed_custody.dart`
- `app/lib/services/wals/local_wal_sync.dart`

Prod `applicationId` stays `com.friend.ios.arm`, the launcher label stays Omi Zhu, and the auth callback scheme stays `omi-arm`. Offline recordings still upload only through `ArmOfflineUploader`. A file is deleted from the phone only after HTTP 200 with `stored: true` and a matching sha256. Capture-commit still does not record `serverAudio` or release the phone copy. Custom STT does not disable offline auto-sync.

Upstream moved pendant mute into `capture_pendant_mute.dart` and now asks the pendant first on reconnect. The mute haptic stayed on the person's own Pause/Resume write. Home keeps ARM conversation cards beside upstream's older-notes row. Bounded realtime STT stayed beside upstream's single-flight polling drain and stop timeout. App version in `app/pubspec.yaml` after the merge: `1.0.543+992`.
