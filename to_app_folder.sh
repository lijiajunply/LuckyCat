xcodebuild -project LuckyClash.xcodeproj \
  -scheme LuckyClashMac \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath /tmp/LuckyClashMac-run \
  build && \
rm -rf /Applications/LuckyClashMac.app && \
ditto /tmp/LuckyClashMac-run/Build/Products/Debug/LuckyClashMac.app /Applications/LuckyClashMac.app && \
open /Applications/LuckyClashMac.app