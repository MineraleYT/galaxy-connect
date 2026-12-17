#!/bin/bash
# Builds Tools/SecondScreenBridge/SecondScreenBridge.apk: the tiny Android app
# that starts Samsung's Second screen player over Wi-Fi, without adb.
#
# Needs no Android Studio: it downloads build-tools and the platform API from
# Google's repository on the first run (about 140 MB) into .android-sdk/, which
# git ignores. Set ANDROID_HOME to an existing SDK to skip the download.
set -euo pipefail
cd "$(dirname "$0")"

API=35
BUILD_TOOLS=35.0.0
APP_ID=io.github.mineraleyt.secondscreenbridge
OUT="$(cd ../.. && pwd)/dist/SecondScreenBridge.apk"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
if [ ! -f "$SDK/platforms/android-$API/android.jar" ] || [ ! -x "$SDK/build-tools/$BUILD_TOOLS/aapt2" ]; then
    SDK="$(pwd)/.android-sdk"
    mkdir -p "$SDK"
    if [ ! -f "$SDK/platforms/android-$API/android.jar" ]; then
        echo "Downloading Android platform $API into $SDK"
        rm -rf "$SDK/tmp-platform"
        curl -sL -o "$SDK/platform.zip" "https://dl.google.com/android/repository/platform-${API}_r02.zip"
        mkdir -p "$SDK/tmp-platform" "$SDK/platforms"
        unzip -q -o "$SDK/platform.zip" -d "$SDK/tmp-platform"
        mv "$SDK/tmp-platform"/*/ "$SDK/platforms/android-$API/"
        rm -rf "$SDK/tmp-platform" "$SDK/platform.zip"
    fi
    if [ ! -x "$SDK/build-tools/$BUILD_TOOLS/aapt2" ]; then
        echo "Downloading Android build-tools $BUILD_TOOLS into $SDK"
        rm -rf "$SDK/tmp-tools"
        curl -sL -o "$SDK/build-tools.zip" "https://dl.google.com/android/repository/build-tools_r${API}_macosx.zip"
        mkdir -p "$SDK/tmp-tools" "$SDK/build-tools"
        unzip -q -o "$SDK/build-tools.zip" -d "$SDK/tmp-tools"
        mv "$SDK/tmp-tools"/*/ "$SDK/build-tools/$BUILD_TOOLS/"
        rm -rf "$SDK/tmp-tools" "$SDK/build-tools.zip"
    fi
fi
PLATFORM="$SDK/platforms/android-$API/android.jar"
TOOLS="$SDK/build-tools/$BUILD_TOOLS"
[ -f "$PLATFORM" ] || { echo "build.sh: android.jar not found at $PLATFORM" >&2; exit 1; }

BUILD=build
rm -rf "$BUILD"
mkdir -p "$BUILD/gen" "$BUILD/classes" "$BUILD/dex"

echo "Compiling resources"
"$TOOLS/aapt2" compile --dir res -o "$BUILD/res.zip"
"$TOOLS/aapt2" link \
    -o "$BUILD/base.apk" \
    -I "$PLATFORM" \
    --manifest AndroidManifest.xml \
    --java "$BUILD/gen" \
    --min-sdk-version 29 \
    --target-sdk-version "$API" \
    --version-code 1 \
    --version-name 1.0 \
    "$BUILD/res.zip"

echo "Compiling Java"
find src "$BUILD/gen" -name '*.java' > "$BUILD/sources.txt"
javac --release 11 -cp "$PLATFORM" -d "$BUILD/classes" @"$BUILD/sources.txt"

echo "Dexing"
jar cf "$BUILD/classes.jar" -C "$BUILD/classes" .
"$TOOLS/d8" --release --lib "$PLATFORM" --min-api 29 --output "$BUILD/dex" "$BUILD/classes.jar"

echo "Packaging"
cp "$BUILD/base.apk" "$BUILD/unsigned.apk"
(cd "$BUILD/dex" && zip -q -j ../unsigned.apk classes.dex)
"$TOOLS/zipalign" -f -p 4 "$BUILD/unsigned.apk" "$BUILD/aligned.apk"

KEYSTORE="$SDK/bridge.keystore"
if [ ! -f "$KEYSTORE" ]; then
    echo "Creating the signing key"
    keytool -genkeypair -keystore "$KEYSTORE" -alias bridge \
        -keyalg RSA -keysize 2048 -validity 10950 \
        -storepass android -keypass android \
        -dname "CN=Galaxy Connect Bridge" >/dev/null 2>&1
fi

mkdir -p "$(dirname "$OUT")"
"$TOOLS/apksigner" sign \
    --ks "$KEYSTORE" --ks-pass pass:android --key-pass pass:android \
    --min-sdk-version 29 \
    --out "$OUT" "$BUILD/aligned.apk"

echo "Built $OUT"
"$TOOLS/apksigner" verify --print-certs "$OUT" | head -3
