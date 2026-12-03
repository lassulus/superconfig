{
  lib,
  stdenvNoCC,
  androidenv,
  fetchurl,
  imagemagick,
  jdk17_headless,
  unzip,
  zip,
  # tools/tv-android builds its app with this too.
  pname ? "assist-android",
  appSrc ? ./.,
  # androidx.webkit, for passkeys in a WebView.
  webkit ? true,
  # CI sets them per run; Android only installs updates with a higher versionCode.
  versionCode ? 3,
  versionName ? "3",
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
  maven =
    path: hash:
    fetchurl {
      url = "https://dl.google.com/android/maven2/${path}";
      inherit hash;
    };
  # Java libraries from Google's maven repo; their resources are empty or
  # unused. androidx.webkit: WebSettingsCompat.setWebAuthenticationSupport
  # (passkeys in the WebView). Of its dependencies only androidx.core is
  # needed at runtime (WebViewFeatureInternal uses PackageInfoCompat); the
  # annotation and jspecify ones are compile-time only.
  aars = lib.optionals webkit [
    (maven "androidx/webkit/webkit/1.18.0/webkit-1.18.0.aar" "sha256-8VoL19UfS7jf/dOiz1gp+afemtS6JoL6hdYZAyBQWB8=")
    (maven "androidx/core/core/1.1.0/core-1.1.0.aar" "sha256-dsfPvllv48CaaYO/HInoiSmcCKyaO1LOUYKgiNBWZH4=")
  ];
in
# Unsigned release APK; tools/assist/flake-module.nix has the signer.
stdenvNoCC.mkDerivation {
  inherit pname;
  src = appSrc;
  version = versionName;
  nativeBuildInputs = [
    imagemagick
    jdk17_headless
    unzip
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

    mkdir -p libs
    for aar in ${toString aars}; do
      unzip -p $aar classes.jar > libs/$(stripHash $aar).jar
    done
    javac -source 8 -target 8 -Xlint:-options -encoding UTF-8 \
      -bootclasspath ${androidJar} -cp "$(echo libs/*.jar | tr ' ' :)" \
      -d classes $(find src -name '*.java')
    ${buildTools}/d8 --release --min-api 34 --lib ${androidJar} --output . \
      $(find classes -name '*.class') $(find libs -name '*.jar')
    touch -d @315532800 classes*.dex
    TZ=UTC zip -X -D unsigned.apk classes*.dex
    runHook postBuild
  '';
  installPhase = ''
    install -Dm444 unsigned.apk $out/${pname}-unsigned.apk
  '';
  passthru = { inherit buildTools; };
}
