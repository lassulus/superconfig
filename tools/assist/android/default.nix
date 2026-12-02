{
  stdenvNoCC,
  androidenv,
  imagemagick,
  jdk17_headless,
  zip,
  # CI sets them per run; Android only installs updates with a higher versionCode.
  versionCode ? 2,
  versionName ? "2",
}:
let
  sdk = androidenv.composeAndroidPackages {
    platformVersions = [ "36" ];
    buildToolsVersions = [ "36.0.0" ];
    includeEmulator = false;
    includeSystemImages = false;
    includeNDK = false;
  };
  sdkRoot = "${sdk.androidsdk}/libexec/android-sdk";
  buildTools = "${sdkRoot}/build-tools/36.0.0";
  androidJar = "${sdkRoot}/platforms/android-36/android.jar";
in
# Unsigned release APK; tools/assist/flake-module.nix has the signer.
stdenvNoCC.mkDerivation {
  pname = "assist-android";
  version = versionName;
  src = ./.;
  nativeBuildInputs = [
    imagemagick
    jdk17_headless
    zip
  ];
  buildPhase = ''
    runHook preBuild
    mkdir -p res/mipmap-xxxhdpi
    magick -size 512x512 xc:'#111' -fill '#4fb477' -draw 'circle 256,256 256,128' \
      -resize 192x192 -strip -define png:exclude-chunks=date,time \
      res/mipmap-xxxhdpi/ic_launcher.png
    ${buildTools}/aapt2 compile --dir res -o res.zip
    ${buildTools}/aapt2 link -o unsigned.apk -I ${androidJar} \
      --manifest AndroidManifest.xml res.zip \
      --min-sdk-version 34 --target-sdk-version 36 \
      --version-code ${toString versionCode} --version-name ${versionName}

    javac -source 8 -target 8 -Xlint:-options -encoding UTF-8 \
      -bootclasspath ${androidJar} -d classes $(find src -name '*.java')
    ${buildTools}/d8 --release --min-api 34 --lib ${androidJar} --output . \
      $(find classes -name '*.class')
    touch -d @315532800 classes*.dex
    TZ=UTC zip -X -D unsigned.apk classes*.dex
    runHook postBuild
  '';
  installPhase = ''
    install -Dm444 unsigned.apk $out/assist-android-unsigned.apk
  '';
  passthru = { inherit buildTools; };
}
