#!/usr/bin/env bash
set -euo pipefail

exec >>/home/run.ans 2>&1
trap 'rc=$?; printf "[%s] ERROR: comando=%q | linea=%s | exit=%s\n" \
  "$(date -Is)" "$BASH_COMMAND" "$LINENO" "$rc" >> /home/error.ans; exit "$rc"' ERR

echo "=== Inicio: $(date -Is) ==="

GITLAB_URL="https://git.dcmservidor.ar"
PROJECT_ID="2"

# Update channel to pull. Defaults to "release" — the pinned, known-good build
# production lockers run. Pass "latest" as the first arg for the bleeding-edge
# build (test lockers only). The firmware passes this via `bash -s -- <canal>`;
# an arg-less invocation (old firmware / manual run) resolves "release".
CHANNEL="${1:-release}"
echo "Canal de actualización: ${CHANNEL}"

# The package. PKG_URL replaces it for a test run; the firmware starts this
# script through sudo, which drops the variable, so a locker always takes its
# channel's package.
PKG_URL="${PKG_URL:-$GITLAB_URL/api/v4/projects/$PROJECT_ID/packages/generic/dcmlocker/${CHANNEL}/dcmlocker.tar.gz}"

# The .NET 10 runtime installed when a package needs it and the locker lacks it:
# one pinned file from Microsoft, checked against its published SHA-512. x86_64
# only; a build for an older patch runs on it. Raspbian 11 cannot take it (the
# 32-bit ARM runtime needs glibc 2.34), so a Pi keeps its build.
DOTNET_DIR=/opt/dotnet
RUNTIME10_VERSION="10.0.16"
RUNTIME10_URL="https://builds.dotnet.microsoft.com/dotnet/aspnetcore/Runtime/${RUNTIME10_VERSION}/aspnetcore-runtime-${RUNTIME10_VERSION}-linux-x64.tar.gz"
RUNTIME10_SHA512="83b3fb5c730d118e3dfc23b3ec3bc52b3340bf793a73ed16c1e4d15fc8baf85ebe4b4d52f5ca2dc542dda67a55c060bc8911204ba2f3217d4b644b966cf1aa72"
RUNTIME_PART="/home/aspnetcore-runtime-${RUNTIME10_VERSION}.tar.gz.part"
RUNTIME_STAGE="/home/aspnetcore-runtime-${RUNTIME10_VERSION}.stage"

# Chromium flags the kiosk launcher must carry. The launcher is written once, by
# instalador-ubuntu.sh (all-in-ones) or retrofit-pi.sh (Raspberry Pi), and
# nothing rewrites it afterwards, so a flag added after a locker shipped reaches
# the fleet only from here: each flag below is inserted into whichever launcher
# exists when it is missing. A launcher that is absent or not in the expected
# shape is left as it is — the firmware update goes through either way.
#   --no-first-run   The launcher runs Chromium on a throwaway profile, so every
#                    boot is a first run; without this flag Chromium can open its
#                    first-run page (a "terms of service" stub) over the kiosk.
KIOSK_FLAGS=(--no-first-run)
KIOSK_LAUNCHERS=(/home/kiosk/.local/bin/gnome-kiosk-script /home/pi/kiosk-launcher.sh)

patch_kiosk_launcher() {
  local launcher="$1" flag tmp backup
  [ -f "$launcher" ] || return 0
  if ! grep -qE '^[[:space:]]*chromium-browser[[:space:]]*\\$' "$launcher"; then
    echo "Launcher ${launcher}: sin línea 'chromium-browser \\' reconocible; no se toca"
    return 0
  fi
  for flag in "${KIOSK_FLAGS[@]}"; do
    grep -qF -- "$flag" "$launcher" && continue
    tmp="$(mktemp)"
    # awk, not sed: GNU sed's a/i drops the trailing ' \' continuation on some
    # versions, which would cut the chromium-browser command short. The flag goes
    # right after the `chromium-browser \` line, at its indentation plus two
    # spaces, the way the installers lay the flags out.
    awk -v flag="$flag" '
      { print }
      /^[[:space:]]*chromium-browser[[:space:]]*\\$/ {
        match($0, /^[[:space:]]*/)
        print substr($0, 1, RLENGTH) "  " flag " \\"
      }
    ' "$launcher" > "$tmp"
    if ! grep -qF -- "$flag" "$tmp" || ! bash -n "$tmp"; then
      rm -f "$tmp"
      echo "Launcher ${launcher}: no se pudo insertar ${flag}; queda como estaba"
      continue
    fi
    backup="${launcher}.bak.$(date +%Y%m%d%H%M%S)"
    cp -a "$launcher" "$backup"
    cat "$tmp" > "$launcher"   # overwrite in place: keeps the launcher's owner and mode
    rm -f "$tmp"
    echo "Launcher ${launcher}: agregado ${flag} (backup en ${backup})"
  done
}

APP=/home/DCMLockerLastUbuntu
NEW="${APP}.new"
PKG_PART=/home/dcmlocker.tar.gz.part

# Before the swap, any problem leaves the running build as it is. The locker is
# rebooted anyway: the kiosk stays on its updating screen until the locker
# restarts, so stopping without a reboot would leave it out of service.
keep_current() {
  printf '[%s] ACTUALIZACION NO APLICADA, sigue la version instalada: %s\n' "$(date -Is)" "$1" | tee -a /home/error.ans
  rm -rf "$NEW" "$PKG_PART" "$RUNTIME_PART" "$RUNTIME_STAGE"
  sync
  reboot
  exit 0
}

# The ASP.NET Core major version a build runs on, read from its runtimeconfig;
# empty when the file does not say.
needed_aspnet_major() {
  tr -d ' \t\r\n' < "$1/DCMLocker.Server.runtimeconfig.json" 2>/dev/null \
    | grep -o '"name":"Microsoft.AspNetCore.App","version":"[0-9]*' \
    | head -n 1 | grep -o '[0-9]*$' || true
}

has_aspnet() {
  "$DOTNET_DIR/dotnet" --list-runtimes 2>/dev/null | grep -q "^Microsoft\.AspNetCore\.App $1\."
}

# Installs the pinned .NET 10 runtime next to the ones already in /opt/dotnet.
# The older runtimes stay, and the new `dotnet` command still runs them, so a
# later move back to a .NET 5 build keeps working.
install_dotnet10() {
  echo "Instalando .NET ${RUNTIME10_VERSION} en ${DOTNET_DIR}"
  [ "$(uname -m)" = x86_64 ] \
    || keep_current "esta version necesita .NET 10, que no se puede instalar en $(uname -m)"
  [ -x "$DOTNET_DIR/dotnet" ] || keep_current "falta ${DOTNET_DIR}/dotnet"
  local dir free
  for dir in "$DOTNET_DIR" /home; do
    free="$(df -Pm "$dir" | awk 'NR==2 {print $4}')"
    [ "${free:-0}" -ge 500 ] || keep_current "hay menos de 500 MB libres en ${dir} para instalar .NET 10"
  done

  curl -sfL --retry 3 --connect-timeout 20 -o "$RUNTIME_PART" "$RUNTIME10_URL" \
    || keep_current "no se pudo descargar .NET ${RUNTIME10_VERSION}"
  echo "${RUNTIME10_SHA512}  ${RUNTIME_PART}" | sha512sum -c --quiet - \
    || keep_current "la descarga de .NET ${RUNTIME10_VERSION} no coincide con su suma de control"

  rm -rf "$RUNTIME_STAGE"
  mkdir -p "$RUNTIME_STAGE"
  tar -xzf "$RUNTIME_PART" -C "$RUNTIME_STAGE" \
    || keep_current "no se pudo descomprimir .NET ${RUNTIME10_VERSION}"
  "$RUNTIME_STAGE/dotnet" --list-runtimes 2>/dev/null | grep -q "^Microsoft\.AspNetCore\.App ${RUNTIME10_VERSION} " \
    || keep_current ".NET ${RUNTIME10_VERSION} no arranca en este sistema"

  # Everything but the `dotnet` command is new files and folders. The command is
  # replaced last, by a rename, because the running firmware is using it.
  local entry
  for entry in "$RUNTIME_STAGE"/* "$RUNTIME_STAGE"/.[!.]*; do
    [ -e "$entry" ] || continue
    [ "$(basename "$entry")" = dotnet ] && continue
    cp -a "$entry" "$DOTNET_DIR"/ || keep_current "no se pudo copiar .NET ${RUNTIME10_VERSION} a ${DOTNET_DIR}"
  done
  [ -e "$DOTNET_DIR/dotnet.pre-net10" ] || cp -a "$DOTNET_DIR/dotnet" "$DOTNET_DIR/dotnet.pre-net10" \
    || keep_current "no se pudo guardar una copia de ${DOTNET_DIR}/dotnet"
  { cp -a "$RUNTIME_STAGE/dotnet" "$DOTNET_DIR/dotnet.new" && mv -f "$DOTNET_DIR/dotnet.new" "$DOTNET_DIR/dotnet"; } \
    || keep_current "no se pudo reemplazar ${DOTNET_DIR}/dotnet"

  if ! has_aspnet 10; then
    mv -f "$DOTNET_DIR/dotnet.pre-net10" "$DOTNET_DIR/dotnet"
    keep_current "despues de instalar .NET ${RUNTIME10_VERSION}, ${DOTNET_DIR}/dotnet no lo lista"
  fi
  rm -rf "$RUNTIME_STAGE" "$RUNTIME_PART"
  "$DOTNET_DIR/dotnet" --list-runtimes
}

cd /home

find /home -maxdepth 1 -type f -name 'eventos-*' -print -delete

rm -rf "$NEW" "$PKG_PART"
mkdir -p "$NEW"
# To a file first: a download cut halfway must not reach tar as a short build.
curl -sfL --retry 3 --connect-timeout 20 -o "$PKG_PART" "$PKG_URL" \
  || keep_current "no se pudo descargar el paquete del canal ${CHANNEL}"
tar -xzf "$PKG_PART" -C "$NEW" || keep_current "el paquete descargado esta danado"
rm -f "$PKG_PART"
[ -f "$NEW/DCMLocker.Server.dll" ] || keep_current "el paquete no trae DCMLocker.Server.dll"

NEEDED="$(needed_aspnet_major "$NEW")"
[ -n "$NEEDED" ] || keep_current "no se pudo leer que version de .NET necesita el paquete"
echo "El paquete necesita ASP.NET Core ${NEEDED}"
if ! has_aspnet "$NEEDED"; then
  [ "$NEEDED" = 10 ] || keep_current "el paquete necesita .NET ${NEEDED}, que no esta instalado"
  install_dotnet10
fi

rm -rf /home/DCMLockerLastUbuntu.old
mv /home/DCMLockerLastUbuntu /home/DCMLockerLastUbuntu.old
mv /home/DCMLockerLastUbuntu.new /home/DCMLockerLastUbuntu

# The `|| echo` keeps an unexpected failure inside the patch from tripping the
# ERR trap: the firmware is already swapped, and the reboot below must happen.
for launcher in "${KIOSK_LAUNCHERS[@]}"; do
  patch_kiosk_launcher "$launcher" || echo "Launcher ${launcher}: parche omitido por un error inesperado"
done

sync
reboot
