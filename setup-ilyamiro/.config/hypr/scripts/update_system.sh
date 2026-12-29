#!/usr/bin/env bash

# Clear terminal screen
clear

echo "========================================================"
echo "   ACTUALIZACIÓN COMPLETA DEL SISTEMA Y LIMPIEZA (CachyOS)"
echo "========================================================"
echo

# Variables de entorno para compilación de paquetes Rust/Cargo desde AUR
export CARGO_NET_GIT_FETCH_WITH_CLI=true

# Paquetes de AUR excluidos de reconstrucción automática (falsos positivos de checkrebuild)
# penguins-eggs incluye un binario grub-bios-setup (i386-pc) que siempre reporta libdevmapper.so.1.02.1
REBUILD_IGNORE=("penguins-eggs")

# Mirrors de CachyOS conocidos por servir .db y .db.sig desfasados por caché CDN rota
BAD_CACHY_MIRRORS_REGEX='krfoss\.org'

has_errors=false
failed_steps=()
suggested_solutions=()
LAST_ERROR_LOG="/tmp/update_system_last_error.log"
TMP_STEP_LOG=$(mktemp /tmp/update_system_step.XXXXXX.log)

# -----------------------------------------------------------------------------
# Funciones auxiliares: ejecución con registro PTY y autodiagnóstico de errores
# -----------------------------------------------------------------------------
run_logged() {
    local cmd="$1"
    : > "$TMP_STEP_LOG"
    if command -v script &>/dev/null; then
        script -q -e -c "$cmd" "$TMP_STEP_LOG"
        return $?
    else
        bash -c "$cmd" 2>&1 | tee "$TMP_STEP_LOG"
        return "${PIPESTATUS[0]}"
    fi
}

diagnose_log() {
    local step_name="$1"
    local aur_cmd="${AUR_HELPER:-paru}"
    local aur_upgrade_cmd="paru -Sua --skipreview --sudoloop"
    if [ "$aur_cmd" = "yay" ]; then
        aur_upgrade_cmd="yay -Sua --devel --sudoloop --answerdiff None --answerclean None"
    fi

    local clean_log
    clean_log=$(sed -E 's/\x1B\[[0-9;?]*[ -/]*[@-~]//g; s/\r//g' "$TMP_STEP_LOG" 2>/dev/null)

    # Guardar copia del último error para inspección si se necesita
    printf '=== ERROR EN: %s (%s) ===\n%s\n' "$step_name" "$(date +'%Y-%m-%d %H:%M:%S')" "$clean_log" > "$LAST_ERROR_LOG"

    local matched=false

    # Caso 1: Conflicto de archivos pertenecientes a otro paquete instalado
    local conflict_line=""
    conflict_line=$(printf '%s\n' "$clean_log" | grep -E 'ya existe en el sistema de archivos \(es parte de |exists in filesystem \(owned by ' | head -n 1)
    if [ -n "$conflict_line" ]; then
        local new_pkg old_pkg
        new_pkg=$(printf '%s\n' "$conflict_line" | sed -E 's/^([^:[:space:]]+):.*/\1/')
        old_pkg=$(printf '%s\n' "$conflict_line" | sed -E 's/.*\((es parte de |owned by )([^)]+)\).*/\2/')
        if [ -n "$new_pkg" ] && [ -n "$old_pkg" ] && [ "$new_pkg" != "$conflict_line" ] && [ "$old_pkg" != "$conflict_line" ]; then
            suggested_solutions+=("Conflicto de archivos: '$new_pkg' trae los mismos archivos que '$old_pkg'.
    Ejecuta en esta terminal:
      sudo pacman -Rdd $old_pkg && sudo pacman -S --asdeps $new_pkg && $aur_upgrade_cmd")
            matched=true
        fi
    fi

    # Caso 2: Conflicto de archivos sin dueño en el sistema de archivos
    if [ "$matched" = false ]; then
        local unowned_line=""
        unowned_line=$(printf '%s\n' "$clean_log" | grep -E 'ya existe en el sistema de archivos|exists in filesystem' | grep -vE '\(es parte de |\(owned by ' | head -n 1)
        if [ -n "$unowned_line" ]; then
            local conflict_pkg conflict_path
            conflict_pkg=$(printf '%s\n' "$unowned_line" | sed -E 's/^([^:[:space:]]+):.*/\1/')
            conflict_path=$(printf '%s\n' "$unowned_line" | awk '{print $2}')
            suggested_solutions+=("Archivo sin propietario en conflicto ($conflict_path) al instalar '$conflict_pkg'.
    Verifica ese archivo y, si es seguro sobrescribirlo, ejecuta:
      sudo pacman -S --overwrite '$conflict_path' $conflict_pkg && $aur_upgrade_cmd")
            matched=true
        fi
    fi

    # Caso 3: Librería compartida (.so) faltante durante compilación
    if printf '%s\n' "$clean_log" | grep -qE 'libsndio\.so|cannot open shared object file|necesario para .*\.so.*no se ha encontrado|needed by .*\.so.*not found'; then
        local broken_so="" owner_pkg=""
        broken_so=$(printf '%s\n' "$clean_log" | grep -oE '/usr/lib[^[:space:],:]*\.so[^[:space:],:]*' | head -n 1)
        if [ -n "$broken_so" ] && [ -e "$broken_so" ]; then
            owner_pkg=$(pacman -Qoq "$broken_so" 2>/dev/null | head -n 1)
        fi
        if [ -n "$owner_pkg" ]; then
            suggested_solutions+=("Librería compartida desactualizada en '$owner_pkg' ($broken_so).
    Recompila ese paquete y reintenta ejecutando:
      $aur_cmd -S --rebuild $owner_pkg && $aur_upgrade_cmd")
        else
            suggested_solutions+=("Falta una librería compartida (.so) en algún paquete de AUR.
    Revisa qué paquete necesita recompilación y reconstrúyelo:
      checkrebuild -v")
        fi
        matched=true
    fi

    # Caso 4: Error de clave PGP desconocida al verificar fuentes de AUR
    local missing_key=""
    missing_key=$(printf '%s\n' "$clean_log" | grep -oE '(clave pública desconocida|unknown public key) [0-9A-Fa-f]+' | awk '{print $NF}' | head -n 1)
    if [ -n "$missing_key" ]; then
        suggested_solutions+=("Falta importar la clave PGP '$missing_key' para validar un paquete de AUR.
    Ejecuta:
      gpg --recv-keys $missing_key && $aur_upgrade_cmd")
        matched=true
    fi

    # Caso 5: Error de firmas / keyring / mirrors desincronizados
    if [ "$matched" = false ] && printf '%s\n' "$clean_log" | grep -qiE 'firma.*(no es válida|inválida|corrupt)|invalid or corrupted|could not verify signatures|marginal trust|unknown trust'; then
        suggested_solutions+=("Error de firmas o mirror desincronizado (ej. *.krfoss.org sirviendo .db viejo con .db.sig nuevo).
    Desactiva krfoss.org, prioriza cdn77.cachyos.org y sincroniza ejecutando:
      sudo sed -i -E 's|^(Server = .*krfoss\.org)|# \1|' /etc/pacman.d/cachyos*mirrorlist && sudo pacman -Syyu")
        matched=true
    fi

    # Caso 6: Error de autenticación SSH/Git en Cargo (paquetes Rust de AUR)
    if printf '%s\n' "$clean_log" | grep -qiE 'failed to authenticate when downloading repository|attempted ssh-agent authentication|net\.git-fetch-with-cli'; then
        suggested_solutions+=("Cargo falló al autenticar un repositorio GitHub por SSH.
    Asegúrate de usar 'pushInsteadOf' en ~/.gitconfig y ejecuta:
      CARGO_NET_GIT_FETCH_WITH_CLI=true $aur_upgrade_cmd")
        matched=true
    fi

    # Caso 7: Conflictos de paquetes o dependencias rotas entre paquetes
    if [ "$matched" = false ] && printf '%s\n' "$clean_log" | grep -qiE 'están en conflicto|are in conflict|rompe la dependencia|breaks dependency|could not satisfy dependencies'; then
        local dep_detail
        dep_detail=$(printf '%s\n' "$clean_log" | grep -iE 'están en conflicto|are in conflict|rompe la dependencia|breaks dependency|could not satisfy dependencies' | head -n 3 | sed 's/^/      /')
        suggested_solutions+=("Conflicto de dependencias detectado:
$dep_detail
    Revisa el paquete antiguo en conflicto, desinstálalo si corresponde y reintenta:
      $aur_upgrade_cmd")
        matched=true
    fi

    # Caso 8: Error de compilación en un paquete AUR (build/prepare/check)
    if [ "$matched" = false ] && printf '%s\n' "$clean_log" | grep -qE 'error: (falló al compilar|failed to build)|Se produjo un fallo en (prepare|build|check|package)|A failure occurred in (prepare|build|check|package)'; then
        local failed_pkg=""
        failed_pkg=$(printf '%s\n' "$clean_log" | grep -oE '(falló al compilar|failed to build):? [a-zA-Z0-9@._+-]+' | awk '{print $NF}' | head -n 1)
        if [ -n "$failed_pkg" ]; then
            suggested_solutions+=("Falló la compilación del paquete AUR '$failed_pkg'.
    Intenta limpiar su caché de compilación y recompilarlo desde cero:
      rm -rf ~/.cache/$aur_cmd/clone/$failed_pkg ~/.cache/$aur_cmd/$failed_pkg && $aur_cmd -S --rebuild $failed_pkg")
        else
            suggested_solutions+=("Falló la compilación de un paquete de AUR.
    Revisa el log completo en $LAST_ERROR_LOG y reintenta limpiando su caché en ~/.cache/$aur_cmd/.")
        fi
        matched=true
    fi

    # Caso 9: Error de red / DNS / espejo caído
    if [ "$matched" = false ] && printf '%s\n' "$clean_log" | grep -qiE 'Could not resolve host|Fallo temporal en la resolución del nombre|failed retrieving file|error sending request|connection timed out'; then
        suggested_solutions+=("Error de conexión o servidor mirror temporalmente caído.
    Verifica tu red y ejecuta:
      sudo cachyos-rate-mirrors && sudo pacman -Syyu && $aur_upgrade_cmd")
        matched=true
    fi

    # Caso genérico si ningún patrón específico coincidió
    if [ "$matched" = false ]; then
        suggested_solutions+=("Error en '$step_name'. Revisa el registro guardado ejecutando:
      tail -n 40 $LAST_ERROR_LOG")
    fi
}

fix_cachyos_mirrors() {
    local changed=false
    local mfile arch_token cdn_line first_server
    for mfile in /etc/pacman.d/cachyos-mirrorlist /etc/pacman.d/cachyos-v3-mirrorlist /etc/pacman.d/cachyos-v4-mirrorlist; do
        [ -f "$mfile" ] || continue
        # shellcheck disable=SC2016
        case "$mfile" in
            *-v3-mirrorlist) arch_token='$arch_v3' ;;
            *-v4-mirrorlist) arch_token='$arch_v4' ;;
            *) arch_token='$arch' ;;
        esac
        cdn_line="Server = https://cdn77.cachyos.org/repo/${arch_token}/\$repo"

        if grep -Eq "^[[:space:]]*Server[[:space:]]*=.*${BAD_CACHY_MIRRORS_REGEX}" "$mfile"; then
            sudo sed -i -E "s|^([[:space:]]*Server[[:space:]]*=.*${BAD_CACHY_MIRRORS_REGEX})|# [desactivado por cache/firma rota] \1|" "$mfile"
            changed=true
        fi

        first_server=$(grep -Em1 '^[[:space:]]*Server[[:space:]]*=' "$mfile" || true)
        if [[ "$first_server" != *"cdn77.cachyos.org"* ]]; then
            sudo sed -i -E '/^[[:space:]]*Server[[:space:]]*=.*cdn77\.cachyos\.org/d' "$mfile"
            sudo sed -i "1i ${cdn_line}" "$mfile"
            changed=true
        fi
    done

    if [ "$changed" = true ]; then
        echo "🔧 Mirrors de CachyOS saneados: se desactivó 'krfoss.org' y se priorizó 'cdn77.cachyos.org'."
        return 0
    fi
    return 1
}

cleanup() {
    kill "${SUDO_KEEPALIVE_PID:-}" 2>/dev/null || true
    rm -f "$TMP_STEP_LOG"
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# 0. Autenticación sudo única (evita bloqueos de Polkit / Shelly y expiración)
# -----------------------------------------------------------------------------
echo "--> 0. Verificando permisos de administrador (sudo)..."
if ! sudo -v; then
    echo "❌ No se pudo obtener autenticación con sudo. Abortando."
    echo
    echo "Presione cualquier tecla para cerrar esta ventana..."
    read -n 1 -s -r
    exit 1
fi

# Mantener activa la sesión de sudo mientras duran las compilaciones largas de AUR
(
    while true; do
        sudo -n true
        sleep 50
        kill -0 "$$" 2>/dev/null || exit
    done
) &
SUDO_KEEPALIVE_PID=$!

# Verificar si hay un bloqueo activo de pacman
if [ -f /var/lib/pacman/db.lck ]; then
    if pgrep -x pacman >/dev/null || pgrep -x paru >/dev/null || pgrep -x yay >/dev/null; then
        echo "⚠️  Hay otro gestor de paquetes ejecutándose actualmente (/var/lib/pacman/db.lck)."
        echo "    Espera a que termine antes de volver a ejecutar este script."
        echo
        echo "Presione cualquier tecla para cerrar esta ventana..."
        read -n 1 -s -r
        exit 1
    else
        echo "⚠️  Se detectó un archivo de bloqueo huérfano (/var/lib/pacman/db.lck). Eliminándolo..."
        sudo rm -f /var/lib/pacman/db.lck
    fi
fi

# Seleccionar helper de AUR disponible (prioriza paru en CachyOS)
AUR_HELPER=""
if command -v paru &>/dev/null; then
    AUR_HELPER="paru"
elif command -v yay &>/dev/null; then
    AUR_HELPER="yay"
fi

# -----------------------------------------------------------------------------
# 1. Actualización de repositorios oficiales y CachyOS (con recuperación de mirrors/firmas)
# -----------------------------------------------------------------------------
echo
echo "--> 1. Sincronizando y actualizando repositorios oficiales y CachyOS..."
pacman_sync_flag="-Syu"
if fix_cachyos_mirrors; then
    pacman_sync_flag="-Syyu"
fi

if ! run_logged "sudo pacman $pacman_sync_flag"; then
    echo
    echo "⚠️  Falló 'pacman $pacman_sync_flag' (posible mirror desincronizado o firma desfasada)."
    if command -v cachyos-rate-mirrors &>/dev/null; then
        echo "    Regenerando mirrors de CachyOS con 'cachyos-rate-mirrors'..."
        sudo cachyos-rate-mirrors || true
        fix_cachyos_mirrors || true
    fi
    echo "    Verificando keyrings (archlinux-keyring y cachyos-keyring)..."
    sudo pacman -Sy --needed --noconfirm archlinux-keyring cachyos-keyring || true

    echo "    Reintentando actualización completa con 'sudo pacman -Syyu'..."
    if ! run_logged "sudo pacman -Syyu"; then
        echo "❌ Error al actualizar repositorios oficiales/CachyOS."
        has_errors=true
        failed_steps+=("Repositorios oficiales / CachyOS (pacman)")
        diagnose_log "Repositorios oficiales / CachyOS (pacman)"
    fi
fi

# -----------------------------------------------------------------------------
# 2. Reconstrucción automática de paquetes AUR con librerías compartidas rotas
#    (Evita fallos como libcava -> libsndio.so.7 antes de compilar libastal-cava-git)
# -----------------------------------------------------------------------------
if [ -n "$AUR_HELPER" ] && command -v checkrebuild &>/dev/null; then
    echo
    echo "--> 2. Verificando paquetes AUR con librerías compartidas rotas (checkrebuild)..."
    mapfile -t broken_aur < <(checkrebuild 2>/dev/null | awk '$1 == "foreign" {print $2}' | sort -u)

    to_rebuild=()
    for pkg in "${broken_aur[@]}"; do
        skip=false
        for ignored in "${REBUILD_IGNORE[@]}"; do
            if [ "$pkg" = "$ignored" ]; then
                skip=true
                break
            fi
        done
        if [ "$skip" = false ]; then
            to_rebuild+=("$pkg")
        fi
    done

    if [ "${#to_rebuild[@]}" -gt 0 ]; then
        echo "🔧 Paquetes AUR que necesitan recompilación tras cambios de librerías: ${to_rebuild[*]}"
        rebuild_list="${to_rebuild[*]}"
        if [ "$AUR_HELPER" = "paru" ]; then
            if ! run_logged "paru -S --rebuild --needed --skipreview --sudoloop --noconfirm $rebuild_list"; then
                echo "⚠️  No se pudieron recompilar todos los paquetes rotos ($rebuild_list)."
                has_errors=true
                failed_steps+=("Recompilación AUR ($rebuild_list)")
                diagnose_log "Recompilación AUR ($rebuild_list)"
            fi
        else
            if ! run_logged "yay -S --rebuild --needed --sudoloop --answerdiff None --answerclean None --noconfirm $rebuild_list"; then
                echo "⚠️  No se pudieron recompilar todos los paquetes rotos ($rebuild_list)."
                has_errors=true
                failed_steps+=("Recompilación AUR ($rebuild_list)")
                diagnose_log "Recompilación AUR ($rebuild_list)"
            fi
        fi
    else
        echo "✅ No se detectaron paquetes AUR rotos por librerías compartidas."
    fi
fi

# -----------------------------------------------------------------------------
# 3. Actualización de paquetes AUR (paru / yay)
# -----------------------------------------------------------------------------
echo
if [ -n "$AUR_HELPER" ]; then
    echo "--> 3. Actualizando paquetes de AUR con '$AUR_HELPER'..."
    if [ "$AUR_HELPER" = "paru" ]; then
        if ! run_logged "paru -Sua --skipreview --sudoloop"; then
            echo "⚠️  Hubo un error al actualizar uno o más paquetes de AUR."
            has_errors=true
            failed_steps+=("Actualización AUR (paru)")
            diagnose_log "Actualización AUR (paru)"
        fi
    else
        if ! run_logged "yay -Sua --devel --sudoloop --answerdiff None --answerclean None"; then
            echo "⚠️  Hubo un error al actualizar uno o más paquetes de AUR."
            has_errors=true
            failed_steps+=("Actualización AUR (yay)")
            diagnose_log "Actualización AUR (yay)"
        fi
    fi
else
    echo "--> 3. No se encontró 'paru' ni 'yay'. Omitiendo actualización de AUR."
fi

# -----------------------------------------------------------------------------
# 4. Actualización de Flatpak (si existe)
# -----------------------------------------------------------------------------
if command -v flatpak &>/dev/null; then
    echo
    echo "--> 4. Buscando y aplicando actualizaciones de Flatpak..."
    if ! flatpak update -y; then
        echo "Reintentando actualización de Flatpak sin diferencias estáticas (--no-static-deltas)..."
        if ! flatpak update -y --no-static-deltas; then
            echo "⚠️  No se pudo completar la actualización de Flatpak."
            has_errors=true
            failed_steps+=("Flatpak")
            suggested_solutions+=("Error al actualizar Flatpak. Reintenta con:
      flatpak repair --user && flatpak update -y")
        fi
    fi
fi

# -----------------------------------------------------------------------------
# 5. Limpieza del sistema
# -----------------------------------------------------------------------------
echo
echo "--> 5. Realizando tareas de limpieza..."

# Huérfanos de pacman
mapfile -t orphans < <(pacman -Qtdq 2>/dev/null)
if [ "${#orphans[@]}" -gt 0 ]; then
    echo "Eliminando paquetes huérfanos de Pacman: ${orphans[*]}"
    sudo pacman -Rns --noconfirm "${orphans[@]}" || true
else
    echo "No hay paquetes huérfanos de Pacman para eliminar."
fi

# Limpieza de dependencias de compilación innecesarias de AUR
if [ "$AUR_HELPER" = "paru" ]; then
    paru -c --noconfirm 2>/dev/null || true
elif [ "$AUR_HELPER" = "yay" ]; then
    yay -Yc --noconfirm 2>/dev/null || true
fi

# Limpieza de caché de paquetes (mantiene las últimas 2 versiones)
if command -v paccache &>/dev/null; then
    echo "Limpiando caché de paquetes antigua (paccache -rk2)..."
    sudo paccache -rk2
else
    echo "Limpiando caché de pacman (pacman -Sc)..."
    sudo pacman -Sc --noconfirm
fi

# Limpieza de Flatpak unused runtimes
if command -v flatpak &>/dev/null; then
    echo "Eliminando runtimes y aplicaciones Flatpak sin usar..."
    flatpak uninstall --unused -y 2>/dev/null || true
fi

# -----------------------------------------------------------------------------
# 6. Comprobación de reinicio, resumen y soluciones sugeridas
# -----------------------------------------------------------------------------
echo
echo "--> 6. Comprobando estado del kernel y reinicio del sistema..."
reboot_needed=false
running_kernel=$(uname -r)

if [ ! -d "/usr/lib/modules/$running_kernel" ]; then
    reboot_needed=true
    echo "⚠️  ¡El kernel actual ha sido actualizado! (Kernel en ejecución: $running_kernel)"
fi

# Buscar si se actualizaron paquetes críticos en la última transacción de pacman
last_upgrade_logs=$(tail -n 100 /var/log/pacman.log 2>/dev/null | grep -E "upgraded (linux|systemd|dbus|wayland|hyprland|mesa|glibc)" | tail -n 10)
if [ -n "$last_upgrade_logs" ]; then
    reboot_needed=true
    echo "⚠️  Se actualizaron paquetes críticos recientemente:"
    echo "$last_upgrade_logs"
fi

echo
if [ "$has_errors" = true ]; then
    echo "========================================================"
    echo "  ⚠️  Actualización finalizada CON ADVERTENCIAS:"
    for step in "${failed_steps[@]}"; do
        echo "      - $step"
    done
    echo "========================================================"
    if [ "${#suggested_solutions[@]}" -gt 0 ]; then
        echo
        echo "💡 SOLUCIÓN SUGERIDA (comandos a ejecutar):"
        echo "--------------------------------------------------------"
        for sol in "${suggested_solutions[@]}"; do
            echo "  • $sol"
            echo
        done
        echo "  📄 Log completo del error: $LAST_ERROR_LOG"
        echo "--------------------------------------------------------"
    fi
elif [ "$reboot_needed" = true ]; then
    echo "========================================================"
    echo "  ⚠️  RECOMENDADO: Reinicie su equipo para aplicar"
    echo "      los cambios del kernel o paquetes críticos."
    echo "========================================================"
else
    echo "========================================================"
    echo "  ✅  Actualización completada. No es necesario reiniciar."
    echo "========================================================"
fi

# Guardar registro persistente de actualización solo si no hubo errores críticos
mkdir -p "$HOME/.local/state/quickshell/updater" "$HOME/.local/state/serpantinum/updater"
mkdir -p "$HOME/.cache/quickshell/updater" "$HOME/.cache/serpantinum/updater"

if [ "$has_errors" = false ]; then
    date +%Y-%m-%d | tee "$HOME/.local/state/serpantinum/updater/last_update_date" > "$HOME/.local/state/quickshell/updater/last_update_date"
    date +%Y-%m-%d | tee "$HOME/.local/state/serpantinum/updater/last_check_date" > "$HOME/.local/state/quickshell/updater/last_check_date"
    date +%s | tee "$HOME/.local/state/serpantinum/updater/last_check_timestamp" > "$HOME/.local/state/quickshell/updater/last_check_timestamp"

    # Notificar a Quickshell borrando los flags de actualizaciones pendientes
    rm -f "$HOME/.cache/quickshell/updater/update_pending" "$HOME/.cache/serpantinum/updater/update_pending"
    rm -f "$HOME/.cache/quickshell/updater/notified_count" "$HOME/.cache/serpantinum/updater/notified_count"
    rm -f "$HOME/.cache/quickshell/updater/updates_summary.txt" "$HOME/.cache/serpantinum/updater/updates_summary.txt"
fi

echo
if [ "$has_errors" = true ]; then
    echo "Presione [t] para abrir una terminal aquí mismo y ejecutar la solución,"
    echo "o cualquier otra tecla para cerrar esta ventana..."
    read -n 1 -s -r choice
    if [[ "$choice" == "t" || "$choice" == "T" ]]; then
        echo
        echo "Terminal abierta (escribe 'exit' cuando termines):"
        cleanup
        trap - EXIT
        exec "${SHELL:-/bin/bash}"
    fi
else
    echo "Presione cualquier tecla para cerrar esta ventana..."
    read -n 1 -s -r
fi
