# media_kit_libs_android_video, for Dawn Player

A copy of [media_kit_libs_android_video 1.3.8](https://pub.dev/packages/media_kit_libs_android_video/versions/1.3.8), which only
downloads the Android build of libmpv that package:media_kit plays with. Used in
its place through `dependency_overrides` in the app's pubspec.yaml.

The original downloads the "default" build, which reads a chosen list of
formats. Blu-ray subtitles (PGS, pictures instead of text) are not on it: such a
track could be chosen and nothing appeared. This one downloads the "full" build
by the same people, which has everything ffmpeg can read without GPL parts, so
the licence (LGPL) stays the same.

Changed:

- `android/build.gradle`: the four downloads and their checksums (SHA-256, was
  MD5). Release v1.1.11 instead of v1.1.7: the first with "full" files, built
  from the same mpv and ffmpeg.

Can go once media_kit itself ships a build with the `pgssub` decoder on
Android and iOS.
