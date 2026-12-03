{
  perSystem =
    { pkgs, ... }:
    let
      # The SDK is unfree; it only builds the APK and is not part of any system.
      inherit
        (import pkgs.path {
          inherit (pkgs.stdenv.hostPlatform) system;
          config.allowUnfree = true;
          config.android_sdk.accept_license = true;
        })
        androidenv
        ;
    in
    {
      # The Android app TV: the glotz channel (tools/tv) full screen, in
      # picture-in-picture and with the display off. Unsigned; signed like
      # Assist (assist-android-sign), released by .github/workflows/tv-android.yml.
      packages.tv-android = pkgs.callPackage ../assist/android {
        inherit androidenv;
        pname = "tv-android";
        appSrc = ./android;
        webkit = false;
      };
    };
}
