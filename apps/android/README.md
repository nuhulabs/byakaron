# Byakaron for Android

The Android keyboard is a HeliBoard fork kept in its own (private) repository,
[`nuhulabs/byakaron-android`](https://github.com/nuhulabs/byakaron-android), and
pinned here as a git submodule at `apps/android/keyboard` (branch `dev`). This
directory also holds the monorepo-side tooling (`scripts/`).

All typing logic (Avro candidates, paging, learning, personal dictionary,
spelling corrections, settings) lives in the Zig core behind the JNI bridge in
`src/ffi/jni.zig` (class `com.byakaron.engine.ByakaronEngine`). The app only maps
key events to the composer and draws what it returns.

The keyboard itself never opens Byakaron.db, as on iOS: its composer, candidates,
next-word predictions (`byakaron_next_words`, embedded) and "is this a word" checks
run on a session without it (`getOrCreateTransliterationSession`). Only the spell
checkers read the database: the system spell checker service and the spell check
home.

The spell check home is the same: finding misspelled words and where they are,
the personal dictionary and ignored words, fixing one or all of them, and the
word and character counts are the core's `src/Spell/Proofread.zig`
(`nativeSpellIssues`, `nativeSpellFix`, `nativeSpellFixAll`, `nativeCountWords`,
`nativeCountCharacters`), shared with the iOS app. The app keeps only what is
its own: the IME composing span and phonetic typing.

## Clone

```sh
git clone --recurse-submodules <this-repo-url>
# or, in an existing checkout:
git submodule update --init apps/android/keyboard
```

## Build

Needs Zig, the Android NDK and a JDK. The SDK is `ANDROID_HOME` /
`ANDROID_SDK_ROOT`, else Android Studio's default location
(`~/Library/Android/sdk`, `~/Android/Sdk`, `%LOCALAPPDATA%\Android\Sdk`); the
NDK is `-Dandroid-ndk=<dir>`, `ANDROID_NDK_ROOT` / `ANDROID_NDK_HOME`, else the
newest under the SDK's `ndk/`. Without `JAVA_HOME`, Gradle gets Android Studio's
bundled JDK.

```sh
zig build android          # → zig-out/bin/Byakaron-debug.apk
zig build dev -- android   # debug build onto the connected device, then open it
zig build pack -- android  # → zig-out/pkg/Byakaron.apk + Byakaron.aab, with Byakaron.db
```

Every step first builds `libbyakaron.so` for arm64-v8a, armeabi-v7a and x86_64
into `zig-out/lib/android/jniLibs/<abi>/` (`zig build android-lib` does only
that); the others then run Gradle in the submodule (`src/build/gradle.zig`).
The submodule commits no `.so`: Gradle reads the libraries straight from the
parent's `zig-out/lib/android/jniLibs/`, the way the iOS project links
`zig-out/lib/ios/Byakaron.xcframework`.

Opening `apps/android/keyboard` in Android Studio works too: its `preBuild`
runs `zig build android-lib` in this repo first (Zig from `byakaron.zig` in
`local.properties`, `$ZIG`, or the usual install paths). The Android project
builds only as this submodule; cloned on its own, Gradle stops with an error
naming the missing parent. `pack -- android` also copies
Byakaron.db (as built by `zig build gen -- db`, or `-Dspell-db=<path>`, `-Ddb-words=N`)
into `app/src/main/assets/byakaron/`, then builds the sideload APK
(`assembleRelease`) and the Play Store bundle (`bundleRelease`). Both are
signed when `RELEASE_STORE_FILE` and friends are set (`app/build.gradle.kts`).
`-Dandroid-api=<level>` sets the minimum API (default `21`).

## Develop inside the submodule

The submodule is a normal clone of `byakaron-android`. Work, commit and push
there, then record the new commit here:

```sh
cd apps/android/keyboard
git switch dev            # submodules check out a detached HEAD by default
# ... edit, build, test ...
git commit -am "..." && git push

cd ../../..
git add apps/android/keyboard   # bump the gitlink to the pushed commit
git commit -m "chore(android): bump keyboard"
```

To pull the latest `dev` into the submodule: `git submodule update --remote apps/android/keyboard`.

Changes to the JNI surface touch both repos: change `src/ffi/jni.zig` here and
the `external fun`s in `app/src/main/java/com/byakaron/engine/ByakaronEngine.kt`
there, rebuild (Gradle rebuilds the `.so`), and land both.

## Pull HeliBoard upstream

`byakaron-android` is a fork of [HeliBoard](https://github.com/Helium314/HeliBoard)
but not a GitHub fork, so merge upstream by hand inside the submodule:

```sh
cd apps/android/keyboard
git remote add upstream https://github.com/Helium314/HeliBoard.git   # once
git fetch upstream && git merge upstream/main
```

Resolve conflicts, build, push to `byakaron-android`, then bump the gitlink here
as above.
