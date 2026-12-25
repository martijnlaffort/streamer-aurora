# media_kit_libs_ios_video, for Dawn Player

A copy of [media_kit_libs_ios_video 1.1.4](https://pub.dev/packages/media_kit_libs_ios_video/versions/1.1.4), which only
downloads the iOS build of libmpv that package:media_kit plays with. Used in
its place through `dependency_overrides` in the app's pubspec.yaml.

The original downloads the "default" build, which reads a chosen list of
formats. Blu-ray subtitles (PGS, pictures instead of text) are not on it: such a
track could be chosen and nothing appeared. This one downloads the "full" build
by the same people, which has everything ffmpeg can read without GPL parts, so
the licence (LGPL) stays the same.

Changed:

- `ios/Makefile`: the download and its checksum. The same release, v0.6.0.

Can go once media_kit itself ships a build with the `pgssub` decoder on
Android and iOS.
