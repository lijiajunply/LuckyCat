#!/bin/sh
set -eu

# Stages the pinned Clash.xcframework slice that matches the current build.
# The binary is not committed; build it with ./ClashPrototype/build.sh or place
# a Clash.xcframework under Frameworks/ first.

framework="$SRCROOT/Frameworks/Clash.xcframework"
if [ ! -d "$framework" ]; then
    echo "Missing $framework. Run ClashPrototype/build.sh or copy a prebuilt Clash.xcframework into Frameworks/." >&2
    exit 1
fi

case "$PLATFORM_NAME" in
    iphonesimulator) slice="ios-arm64_x86_64-simulator" ;;
    iphoneos) slice="ios-arm64" ;;
    macosx) slice="macos-arm64_x86_64" ;;
    *) echo "Unsupported Clash platform: $PLATFORM_NAME" >&2; exit 1 ;;
esac

source="$framework/$slice/Clash.framework"
if [ ! -d "$source" ]; then
    echo "Missing $source" >&2
    exit 1
fi

for architecture in ${ARCHS:-}; do
    xcrun lipo -verify_arch "$architecture" "$source/Clash" || exit 1
    if [ "$PLATFORM_NAME" = "macosx" ]; then
        # The SDK is a static archive: inspect its object build versions, not vtool.
        xcrun otool -l -arch "$architecture" "$source/Clash" | awk -v target="$MACOSX_DEPLOYMENT_TARGET" '
            function version(v, a) { split(v, a, "."); return a[1] * 10000 + a[2] * 100 + a[3] }
            $1 == "minos" { found = 1; if (version($2) > version(target)) invalid = 1 }
            END { if (!found || invalid) { print "Clash SDK requires a newer macOS than " target > "/dev/stderr"; exit 1 } }
        '
    fi
done

destination="$DERIVED_FILE_DIR/Clash.framework"
rm -rf "$destination"
mkdir -p "$DERIVED_FILE_DIR"
cp -R "$source" "$destination"
