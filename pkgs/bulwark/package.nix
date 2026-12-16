# Bulwark Webmail, the full edition (Next.js server: OAuth/OIDC login,
# settings sync), built as Next's standalone server like the upstream image.
{
  lib,
  buildNpmPackage,
  fetchFromGitHub,
  geist-font,
  hanken-grotesk,
  makeWrapper,
  nodejs,
}:
buildNpmPackage (finalAttrs: {
  pname = "bulwark";
  version = "1.22.2";

  src = fetchFromGitHub {
    owner = "bulwarkmail";
    repo = "webmail";
    tag = finalAttrs.version;
    hash = "sha256-GKXlJ/rEy96kCj0RJ5N1GV/kdlxGPDKQiLy2JhWNKh4=";
  };

  npmDepsHash = "sha256-OEHTXSzaydDlZ0A6BzIa7wg9QS6QsI59+3e3gsF91QM=";

  # Two switches in the folder menu, each covering the subfolders too:
  # "Don't mark as read when opened" (no automatic $seen there, also not on
  # reply/forward) and "Leave out of All mail" (out of the All mail, Unread
  # and Starred views and their counts). Kept per login in the synced
  # settings. Made against 1.22.2; fails to apply once upstream moves.
  patches = [ ./folder-toggles.patch ];

  nativeBuildInputs = [ makeWrapper ];

  env = {
    NEXT_TELEMETRY_DISABLED = "1";
    SENTRYCLI_SKIP_DOWNLOAD = "1";
    GIT_COMMIT = finalAttrs.version;
    BULWARK_BUILD_SEED = finalAttrs.version;
    NODE_OPTIONS = "--max-old-space-size=4096";
  };

  # next/font/google downloads at build time: the same fonts from nixpkgs
  # (as nixpkgs' umami does). The mock JMAP server and the tests are left
  # out, as in the upstream Dockerfile.
  postPatch = ''
    substituteInPlace "app/(main)/layout.tsx" \
      --replace-fail 'import { Geist, Geist_Mono, Hanken_Grotesk } from "next/font/google";' \
        'import localFont from "next/font/local";' \
      --replace-fail 'const geistSans = Geist({' 'const geistSans = localFont({ src: "./Geist.ttf",' \
      --replace-fail 'const geistMono = Geist_Mono({' 'const geistMono = localFont({ src: "./GeistMono.ttf",' \
      --replace-fail 'const hankenGrotesk = Hanken_Grotesk({' 'const hankenGrotesk = localFont({ src: "./HankenGrotesk.ttf",' \
      --replace-fail '  subsets: ["latin"],' "" \
      --replace-fail '  subsets: ["latin", "latin-ext"],' ""
    cp "${geist-font}/share/fonts/truetype/Geist[wght].ttf" "app/(main)/Geist.ttf"
    cp "${geist-font}/share/fonts/truetype/GeistMono[wght].ttf" "app/(main)/GeistMono.ttf"
    cp "${hanken-grotesk}/share/fonts/variable/HankenGrotesk[wght].ttf" "app/(main)/HankenGrotesk.ttf"
    rm -rf app/api/dev-jmap
    find . -path ./node_modules -prune -o \
      \( -name __tests__ -o -name "*.test.ts" -o -name "*.test.tsx" \) -prune -exec rm -rf {} \;
  '';

  buildPhase = ''
    runHook preBuild
    node scripts/build-pst-worker.mjs
    node scripts/build-store-worker.mjs
    node scripts/build-plugin-sandbox.mjs
    npx next build --webpack
    node scripts/standalone-guard.mjs
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/share
    cp -r .next/standalone $out/share/bulwark
    cp -r .next/static $out/share/bulwark/.next/static
    cp -r public $out/share/bulwark/public
    makeWrapper ${lib.getExe nodejs} $out/bin/bulwark \
      --add-flags $out/share/bulwark/server.js
    runHook postInstall
  '';

  meta = {
    description = "Webmail for Stalwart over JMAP: mail, calendar, contacts and files";
    homepage = "https://github.com/bulwarkmail/webmail";
    license = lib.licenses.agpl3Only;
    mainProgram = "bulwark";
    platforms = lib.platforms.linux;
  };
})
