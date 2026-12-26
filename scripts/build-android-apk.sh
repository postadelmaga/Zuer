#!/usr/bin/env bash
# Impacchetta Zuer in un APK (M1: NativeActivity + finestra zicro), da Linux e
# SENZA Gradle: `zig build android` produce libzuer.so, poi aapt2 + zipalign +
# apksigner fanno il pacchetto. È la catena minima — nessun classes.dex, perché
# l'activity è quella nativa del framework (vedi android/AndroidManifest.xml).
#
# Uso:  scripts/build-android-apk.sh [--abi ABI] [--no-build] [--install] [--out FILE.apk]
#   --abi       arm64-v8a, x86_64 o all (default: all, un APK con entrambe le librerie;
#               x86_64 serve ai PC e ai tablet Intel/AMD con Android)
#   --no-build  non ricompila libzuer.so (riusa zig-out/android/lib/…)
#   --install   installa l'APK sul dispositivo/emulatore collegato (adb install -r)
#   --out       percorso dell'APK prodotto (default: zig-out/android/Zuer.apk)
#
# Richiede: Android SDK (aapt2, zipalign, apksigner, platforms/android-NN) e NDK.
# Path da $ANDROID_HOME / $ANDROID_NDK_HOME, oppure --sdk/--ndk.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
NDK="${ANDROID_NDK_HOME:-}"
OUT="$ROOT/zig-out/android/Zuer.apk"
ABIS=(arm64-v8a x86_64)
DO_BUILD=1
DO_INSTALL=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --abi)
      case "${2:-}" in
        all) ABIS=(arm64-v8a x86_64) ;;
        arm64-v8a | x86_64) ABIS=("$2") ;;
        *) echo "ABI sconosciuta: ${2:-} (arm64-v8a, x86_64 o all)" >&2; exit 2 ;;
      esac
      shift 2 ;;
    --no-build) DO_BUILD=0; shift ;;
    --install)  DO_INSTALL=1; shift ;;
    --out)      OUT="$2"; shift 2 ;;
    --sdk)      SDK="$2"; shift 2 ;;
    --ndk)      NDK="$2"; shift 2 ;;
    *) echo "opzione sconosciuta: $1" >&2; exit 2 ;;
  esac
done

[[ -n "$SDK" && -d "$SDK" ]] || { echo "✗ Android SDK non trovato: esporta ANDROID_HOME o passa --sdk"; exit 1; }
[[ -n "$NDK" && -d "$NDK" ]] || { echo "✗ Android NDK non trovato: esporta ANDROID_NDK_HOME o passa --ndk"; exit 1; }

# La platform più recente installata (android.jar = le API contro cui aapt2 linka)
# e le build-tools più recenti (aapt2/zipalign/apksigner).
PLATFORM="$(ls -d "$SDK"/platforms/android-* 2>/dev/null | sort -V | tail -1)"
[[ -n "$PLATFORM" && -f "$PLATFORM/android.jar" ]] || { echo "✗ nessuna platform con android.jar in $SDK/platforms"; exit 1; }
TOOLS="$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -1)"
AAPT2="$(command -v aapt2 || echo "$TOOLS/aapt2")"
ZIPALIGN="$(command -v zipalign || echo "$TOOLS/zipalign")"
APKSIGNER="$(command -v apksigner || echo "$TOOLS/apksigner")"
for t in "$AAPT2" "$ZIPALIGN" "$APKSIGNER"; do
  [[ -x "$t" ]] || { echo "✗ tool mancante: $t (installa le build-tools dell'SDK)"; exit 1; }
done

TARGET_SDK="$(basename "$PLATFORM" | sed 's/android-//' | cut -d. -f1)"
MIN_SDK=24  # deve combaciare con l'android_api_level dello step `android` in build.zig

for abi in "${ABIS[@]}"; do
  if [[ $DO_BUILD -eq 1 ]]; then
    echo "→ [1/5] zig build android (libzuer.so, $abi)"
    # -Dndk esplicito: Zig 0.17 non traccia le variabili d'ambiente
    zig build android -Dndk="$NDK" -Dandroid-abi="$abi"
  fi
  SO="$ROOT/zig-out/android/lib/$abi/libzuer.so"
  [[ -f "$SO" ]] || { echo "✗ $SO assente: esegui senza --no-build"; exit 1; }
done

STAGE="$ROOT/zig-out/android/stage"
rm -rf "$STAGE"; mkdir -p "$STAGE/res/mipmap-xxhdpi"

echo "→ [2/5] risorse (tema + icona launcher)"
# Tema scritto a mano in android/res; l'icona viene da icons/ (scripts/gen-icons.sh),
# alle densità che il launcher usa.
cp -r "$ROOT/android/res/." "$STAGE/res/"
for d in mdpi:48 hdpi:72 xhdpi:96 xxhdpi:144 xxxhdpi:192; do
  dpi="${d%%:*}"; s="${d##*:}"
  mkdir -p "$STAGE/res/mipmap-$dpi"
  cp "$ROOT/icons/png/zuer-$s.png" "$STAGE/res/mipmap-$dpi/ic_launcher.png"
done

echo "→ [3/5] aapt2 (manifest + risorse → APK base)"
mkdir -p "$STAGE/compiled"
"$AAPT2" compile --dir "$STAGE/res" -o "$STAGE/compiled/res.zip" >/dev/null
"$AAPT2" link \
  -I "$PLATFORM/android.jar" \
  --manifest "$ROOT/android/AndroidManifest.xml" \
  --min-sdk-version "$MIN_SDK" --target-sdk-version "$TARGET_SDK" \
  -o "$STAGE/base.apk" \
  "$STAGE/compiled/res.zip" >/dev/null

echo "→ [4/5] libreria nativa nel pacchetto"
# La .so va STORED (non compressa) e allineata a 4 KiB: così il loader la mappa
# direttamente dall'APK (extractNativeLibs implicito a false su SDK ≥ 23) senza
# scompattarla. `zip -0` + `zipalign -p` sono esattamente questo contratto.
for abi in "${ABIS[@]}"; do
  mkdir -p "$STAGE/lib/$abi"
  cp "$ROOT/zig-out/android/lib/$abi/libzuer.so" "$STAGE/lib/$abi/"
  ( cd "$STAGE" && zip -q -0 -X base.apk "lib/$abi/libzuer.so" )
done

echo "→ [5/5] zipalign + firma (debug keystore)"
KS="$HOME/.android/debug.keystore"
if [[ ! -f "$KS" ]]; then
  echo "  · genero il debug keystore"
  mkdir -p "$(dirname "$KS")"
  keytool -genkeypair -keystore "$KS" -storepass android -keypass android \
    -alias androiddebugkey -keyalg RSA -keysize 2048 -validity 10000 \
    -dname "CN=Android Debug,O=Android,C=US" >/dev/null 2>&1
fi
mkdir -p "$(dirname "$OUT")"
"$ZIPALIGN" -f -p 4 "$STAGE/base.apk" "$STAGE/aligned.apk"
"$APKSIGNER" sign --ks "$KS" --ks-pass pass:android --key-pass pass:android \
  --ks-key-alias androiddebugkey --out "$OUT" "$STAGE/aligned.apk"
"$APKSIGNER" verify "$OUT" >/dev/null && echo "  ✓ firma verificata"

echo
echo "✓ APK: $OUT ($(du -h "$OUT" | cut -f1))"
echo "  minSdk $MIN_SDK · targetSdk $TARGET_SDK · abi ${ABIS[*]}"

if [[ $DO_INSTALL -eq 1 ]]; then
  echo
  echo "→ adb install -r"
  adb install -r "$OUT"
  adb shell monkey -p dev.zuer.viewer -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || true
  echo "✓ installato e avviato (log: adb logcat -s zuer:V threaded_app:V)"
fi
