# hexrain-wallpaper — DMS's hexrain wallpaper as an Android live wallpaper
# for shrike. DMS supplies the scene and the same GLES passes as Halmasuit.
#
# This builds the UNSIGNED, aligned APK, reproducibly and without Gradle:
# aapt2 (resources + manifest), javac + d8 (code), zipalign. The signed APK
# shrike installs is hosts/shrike/hexrain-wallpaper.apk, made by
# `nix run .#hexrain-wallpaper-release` with a key that never enters the
# store (see pkgs/hexrain-wallpaper/release.sh); checks.hexrain-wallpaper-
# sync fails when it drifts from this build.
#
# Building accepts the Android SDK license (androidenv's licenseAccepted),
# scoped to this package.
{
  lib,
  stdenvNoCC,
  applyPatches,
  androidenv,
  jdk17_headless,
  qt6,
  zip,
  dms,
}: let
  # Drop the local patch once the DMS pin includes the Android scatter and edge fixes.
  shaders = applyPatches {
    name = "hexrain-android-shaders";
    src = "${dms}/quickshell/Shaders";
    patches = [./android-shader.patch];
    patchFlags = ["-p3" "--fuzz=0"];
  };
  buildToolsVersion = "35.0.0";
  platformVersion = "35";
  sdk =
    ((androidenv.override {licenseAccepted = true;}).composeAndroidPackages {
      platformVersions = [platformVersion];
      buildToolsVersions = [buildToolsVersion];
      includeEmulator = false;
      includeSystemImages = false;
      includeNDK = false;
      includeSources = false;
    }).androidsdk;
  sdkRoot = "${sdk}/libexec/android-sdk";
  buildTools = "${sdkRoot}/build-tools/${buildToolsVersion}";
  androidJar = "${sdkRoot}/platforms/android-${platformVersion}/android.jar";
  version = lib.strings.trim (builtins.readFile ./version);
in
  stdenvNoCC.mkDerivation {
    pname = "hexrain-wallpaper-unsigned";
    inherit version;

    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./AndroidManifest.xml ./res ./java ./tests];
    };

    nativeBuildInputs = [jdk17_headless qt6.qtshadertools zip];
    # qsb wants a UTF-8 locale.
    LANG = "C.UTF-8";
    # qsb is a build tool here; nothing to wrap.
    dontWrapQtApps = true;

    buildPhase = ''
      runHook preBuild
      mkdir -p build/assets build/classes build/dex

      bash ${shaders}/compile-hexrain android build/assets

      javac --release 11 -Xlint:all -Werror -d build/tests \
        java/com/joshsymonds/hexrain/Unlock.java tests/UnlockTest.java
      java -ea -cp build/tests com.joshsymonds.hexrain.UnlockTest

      ${buildTools}/aapt2 compile --dir res -o build/res.zip
      ${buildTools}/aapt2 link -o build/base.apk -I ${androidJar} \
        --manifest AndroidManifest.xml -A build/assets \
        --min-sdk-version 31 --target-sdk-version ${platformVersion} \
        --version-code ${version} --version-name ${version} \
        build/res.zip

      javac --release 11 -encoding UTF-8 -Xlint:all -Werror -classpath ${androidJar} -d build/classes \
        $(find java -name '*.java' | sort)
      ${buildTools}/d8 --release --min-api 31 --lib ${androidJar} --output build/dex \
        $(find build/classes -name '*.class' | sort)

      # Fixed timestamps so the archive is byte-for-byte reproducible.
      cp build/base.apk build/unaligned.apk
      touch -d @315532800 build/dex/classes.dex
      (cd build/dex && TZ=UTC zip -X -q ../unaligned.apk classes.dex)
      ${buildTools}/zipalign -P 16 -f 4 build/unaligned.apk build/hexrain-wallpaper-unsigned.apk
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      cp build/hexrain-wallpaper-unsigned.apk $out
      runHook postInstall
    '';

    passthru = {inherit buildTools;};
  }
