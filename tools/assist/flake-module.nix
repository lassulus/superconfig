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
      android = pkgs.callPackage ./android { inherit androidenv; };
    in
    {
      # The Android app Assist: the Hermes Webapp in a WebView whose GPT-Live
      # call goes on in the background; the assist gesture starts one. Also the
      # glotz TV player (long press on the launcher icon). Unsigned.
      packages.assist-android = android;

      # Aligns and signs the APK with the keystore from
      # `clan vars get coaxmetal hermes-voice-android-signing/keystore`.
      packages.assist-android-sign = pkgs.writeShellApplication {
        name = "assist-android-sign";
        runtimeInputs = [ pkgs.jdk17_headless ];
        text = ''
          PATH=${android.buildTools}:$PATH
          if [ $# -lt 3 ]; then
            echo "usage: assist-android-sign KEYSTORE PASSWORD_FILE OUT_APK [UNSIGNED_APK]" >&2
            exit 1
          fi
          aligned=$(mktemp)
          trap 'rm -f "$aligned"' EXIT
          zipalign -f -p 4 "''${4:-${android}/assist-android-unsigned.apk}" "$aligned"
          apksigner sign --ks "$1" --ks-pass "file:$2" --v4-signing-enabled false --out "$3" "$aligned"
          apksigner verify --print-certs "$3"
        '';
      };
    };
}
