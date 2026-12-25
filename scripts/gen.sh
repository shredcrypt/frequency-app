#!/bin/zsh
# Regenerates the Xcode project. XcodeGen doesn't know Icon Composer icons yet, so fix that file type.
set -euo pipefail
cd ${0:A:h:h}
xcodegen generate
sed -i '' 's/lastKnownFileType = wrapper.icon; path = AppIcon.icon/lastKnownFileType = folder.iconcomposer.icon; path = AppIcon.icon/' Frequency.xcodeproj/project.pbxproj
sed -i '' 's/lastKnownFileType = wrapper.icon; path = AppIconTest.icon/lastKnownFileType = folder.iconcomposer.icon; path = AppIconTest.icon/' Frequency.xcodeproj/project.pbxproj
