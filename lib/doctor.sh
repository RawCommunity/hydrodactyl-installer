#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2034 # counters and globals are consumed by install.sh

# Health checks, repair and swap helpers (--doctor, --repair, --swap).

DOCTOR_ISSUES=0

cpu_cores() {
    nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || printf '1'
}

swap_total_mb() {
    free -m 2>/dev/null | awk '/^Swap:/{print $2}' || printf '0'
}

virt_type() {
    local virt=''
    if has_cmd systemd-detect-virt; then
        virt="$(systemd-detect-virt 2>/dev/null || true)"
        [[ "$virt" == "none" ]] && virt=''
    elif [[ -f /.dockerenv ]]; then
        virt=docker
    fi
    printf '%s' "$virt"
}

is_container_virt() {
    case "${1:-}" in
        openvz | lxc | lxc-libvirt | docker | podman | systemd-nspawn | rkt) return 0 ;;
        *) return 1 ;;
    esac
}

url_scheme() {
    printf '%s' "${1%%://*}"
}

url_host() {
    local rest="${1#*://}"
    rest="${rest%%/*}"
    printf '%s' "${rest%%:*}"
}

url_port() {
    local scheme rest hostport
    scheme="$(url_scheme "$1")"
    rest="${1#*://}"
    hostport="${rest%%/*}"
    if [[ "$hostport" == *:* ]]; then
        printf '%s' "${hostport##*:}"
    elif [[ "$scheme" == "https" ]]; then
        printf '443'
    else
        printf '80'
    fi
}

# http_status URL -> HTTP status code against 127.0.0.1, or empty on failure.
http_status() {
    local url="$1" host port
    host="$(url_host "$url")"
    port="$(url_port "$url")"
    curl -k -sS -o /dev/null --max-time 8 -w '%{http_code}' \
        --resolve "$host:$port:127.0.0.1" "$url" 2>/dev/null || true
}

panel_installed_url() {
    local url=''
    if [[ -f "$PANEL_DIR/.env" ]]; then
        url="$(panel_env_value APP_URL)"
    fi
    if [[ -z "$url" && -f "$PANEL_DIR/docker-compose.yml" ]]; then
        url="$(grep -E '^[[:space:]]*APP_URL:' "$PANEL_DIR/docker-compose.yml" 2>/dev/null |
            head -n1 | sed -E "s/^[^:]+:[[:space:]]*//; s/^['\"]//; s/['\"]$//")"
    fi
    [[ -n "$url" ]] || url='http://localhost'
    printf '%s' "$url"
}

php_fpm_service() {
    local unit=''
    if [[ -n "${PANEL_PHP_BIN:-}" ]]; then
        unit="$(basename "$PANEL_PHP_BIN")-fpm"
    else
        unit="$(basename "$(native_php_bin)")-fpm"
    fi
    if systemctl cat "$unit.service" >/dev/null 2>&1; then
        printf '%s' "$unit"
        return 0
    fi
    systemctl list-unit-files 'php*-fpm.service' --no-legend 2>/dev/null |
        awk '{print $1}' | head -n1 | sed 's/\.service$//'
}

db_service() {
    local svc
    for svc in mariadb mysql mysqld; do
        if systemctl cat "$svc.service" >/dev/null 2>&1; then
            printf '%s' "$svc"
            return 0
        fi
    done
    return 1
}

service_active() {
    systemctl is-active --quiet "$1" 2>/dev/null
}

port_listening() {
    local port="$1"
    if has_cmd ss; then
        ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"
    elif has_cmd netstat; then
        netstat -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"
    else
        (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null
    fi
}

daemon_config_api_port() {
    local port=''
    if [[ -f /etc/pterodactyl/config.yml ]]; then
        port="$(awk '/^api:[[:space:]]*$/ {api=1; next}
            api && /^[^[:space:]]/ {api=0}
            api && /^[[:space:]]+port:/ {gsub(/[^0-9]/, "", $2); print $2; exit}' \
            /etc/pterodactyl/config.yml)"
    fi
    printf '%s' "${port:-8080}"
}

daemon_config_sftp_port() {
    local port=''
    if [[ -f /etc/pterodactyl/config.yml ]]; then
        port="$(awk '/bind_port:/ {gsub(/[^0-9]/, "", $2); print $2; exit}' \
            /etc/pterodactyl/config.yml)"
    fi
    printf '%s' "${port:-2022}"
}

doctor_issue() {
    DOCTOR_ISSUES=$((DOCTOR_ISSUES + 1))
    warn "$@"
}

doctor_service() {
    if service_active "$1"; then
        ok "$(t doctor_service_ok "$1")"
    else
        doctor_issue "$(t doctor_service_fail "$1")"
    fi
}

doctor_port() {
    if port_listening "$1"; then
        ok "$(t doctor_port_ok "$1")"
    else
        doctor_issue "$(t doctor_port_fail "$1")"
    fi
}

doctor_http() {
    local url="$1" status=''
    [[ -n "$url" ]] || return 0
    status="$(http_status "$url")"
    if [[ "$status" =~ ^[23][0-9][0-9]$ ]]; then
        ok "$(t doctor_http_ok "$url" "$status")"
    else
        doctor_issue "$(t doctor_http_fail "$url" "${status:-timeout}")"
    fi
}

doctor_system() {
    local cores mem totalmem diskfree swap virt
    step "$(t doctor_system)"
    cores="$(cpu_cores)"
    mem="$(detect_memory_mb)"
    totalmem="$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/{print $2}' || true)"
    diskfree="$(LC_ALL=C df -h / 2>/dev/null | awk 'NR==2{print $4}' || true)"
    swap="$(LC_ALL=C free -h 2>/dev/null | awk '/^Swap:/{print $2}' || true)"
    virt="$(virt_type)"

    info "$(t doctor_kernel "$(uname -r)" "$ARCH")"
    info "$(t doctor_cpu "$cores")"
    info "$(t doctor_ram "${totalmem:-?}" "${mem:-?}")"
    info "$(t doctor_disk "${diskfree:-?}")"
    info "$(t doctor_swap "${swap:-?}")"
    [[ -n "$virt" ]] && info "$(t doctor_virt "$virt")"

    if [[ "$cores" =~ ^[0-9]+$ ]] && ((cores < 2)); then
        warn "$(t warn_low_cpu "$cores")"
    fi
    if [[ "$mem" =~ ^[0-9]+$ ]] && ((mem < 2048)); then
        warn "$(t warn_low_memory "$mem")"
    fi
    if is_container_virt "$virt"; then
        if daemon_installed wings || daemon_installed elytra; then
            doctor_issue "$(t warn_container_virt_daemon "$virt")"
        else
            info "$(t warn_container_virt_docker "$virt")"
        fi
    fi
}

doctor_panel_native() {
    local key owner cache_owner fpm db svc
    ok "$(t doctor_panel_dir_ok "$PANEL_DIR")"

    key="$(panel_env_value APP_KEY)"
    if [[ -n "$key" ]]; then
        ok "$(t doctor_env_ok)"
    else
        doctor_issue "$(t doctor_env_missing)"
    fi

    owner="$(stat -c '%U' "$PANEL_DIR/storage" 2>/dev/null || true)"
    cache_owner="$(stat -c '%U' "$PANEL_DIR/bootstrap/cache" 2>/dev/null || true)"
    if [[ "$owner" == "${WEB_USER:-www-data}" && "$cache_owner" == "${WEB_USER:-www-data}" ]]; then
        ok "$(t doctor_perms_ok)"
    else
        doctor_issue "$(t doctor_perms_bad)"
    fi

    doctor_service nginx

    fpm="$(php_fpm_service)"
    if [[ -n "$fpm" ]]; then
        doctor_service "$fpm"
    else
        doctor_issue "$(t doctor_service_missing "php-fpm")"
    fi

    db="$(db_service || true)"
    if [[ -n "$db" ]]; then
        doctor_service "$db"
    else
        doctor_issue "$(t doctor_service_missing "mariadb/mysql")"
    fi

    for svc in redis-server pyroq; do
        if systemctl cat "$svc.service" >/dev/null 2>&1; then
            doctor_service "$svc"
        fi
    done
}

doctor_panel_docker() {
    local running='' total=''
    if has_cmd docker && service_active docker; then
        ok "$(t doctor_docker_ok)"
    else
        doctor_issue "$(t doctor_docker_fail)"
        return 0
    fi
    if ! docker compose version >/dev/null 2>&1; then
        doctor_issue "$(t msg_docker_missing)"
        return 0
    fi
    if [[ ! -f "$PANEL_DIR/docker-compose.yml" ]]; then
        doctor_issue "$(t doctor_compose_missing "$PANEL_DIR")"
        return 0
    fi

    running="$(cd "$PANEL_DIR" && docker compose ps --status running --services 2>/dev/null | wc -l | tr -d ' ')"
    total="$(cd "$PANEL_DIR" && docker compose config --services 2>/dev/null | wc -l | tr -d ' ')"
    if [[ "$running" =~ ^[0-9]+$ && "$total" =~ ^[0-9]+$ ]] && ((running > 0 && running == total)); then
        ok "$(t doctor_containers_ok "$running")"
    elif [[ "$running" =~ ^[0-9]+$ ]] && ((running > 0)); then
        doctor_issue "$(t doctor_containers_partial "$running" "$total")"
    else
        doctor_issue "$(t doctor_containers_fail)"
    fi
}

doctor_panel() {
    local native=0 dockerp=0 url
    panel_native_installed && native=1
    panel_docker_installed && dockerp=1
    if [[ "$native" -eq 0 && "$dockerp" -eq 0 ]]; then
        info "$(t doctor_no_panel)"
        return 0
    fi

    url="$(panel_installed_url)"
    if [[ "$native" -eq 1 ]]; then
        step "$(t doctor_panel_title "$(t doctor_kind_native)")"
        doctor_panel_native
        doctor_http "$url"
    fi
    if [[ "$dockerp" -eq 1 ]]; then
        step "$(t doctor_panel_title "$(t doctor_kind_docker)")"
        doctor_panel_docker
        doctor_http "$url"
    fi
}

doctor_daemon() {
    local bin found=0 port sftp
    for bin in wings elytra; do
        daemon_installed "$bin" || continue
        found=1
        step "$(t doctor_daemon_title "$bin")"

        if [[ -x "/usr/local/bin/$bin" ]]; then
            ok "$(t doctor_daemon_bin_ok "$bin")"
        else
            doctor_issue "$(t doctor_daemon_bin_bad "$bin")"
        fi

        if [[ -f /etc/pterodactyl/config.yml ]]; then
            ok "$(t doctor_daemon_cfg_ok)"
            port="$(daemon_config_api_port)"
            sftp="$(daemon_config_sftp_port)"
            doctor_port "$port"
            doctor_port "$sftp"
        else
            doctor_issue "$(t doctor_daemon_cfg_missing)"
        fi

        doctor_service "$bin"
        if has_cmd docker && service_active docker; then
            ok "$(t doctor_docker_ok)"
        else
            doctor_issue "$(t doctor_docker_fail)"
        fi
    done
    [[ "$found" -eq 0 ]] && info "$(t doctor_no_daemon)"
    return 0
}

doctor_firewall() {
    step "$(t doctor_firewall_title)"
    if has_cmd ufw && ufw status 2>/dev/null | grep -qi '^Status: active'; then
        ok "$(t doctor_firewall_ok "ufw")"
    elif has_cmd firewall-cmd && service_active firewalld; then
        ok "$(t doctor_firewall_ok "firewalld")"
    elif has_cmd ufw || has_cmd firewall-cmd; then
        info "$(t doctor_firewall_off)"
    else
        info "$(t doctor_firewall_absent)"
    fi
}

doctor_ssl() {
    local url scheme domain cert
    url="$(panel_installed_url)"
    scheme="$(url_scheme "$url")"
    [[ "$scheme" == "https" ]] || return 0
    domain="$(url_host "$url")"
    is_local_domain "$domain" && return 0

    step "$(t doctor_ssl_title)"
    if ! has_cmd openssl; then
        info "$(t doctor_ssl_skip)"
        return 0
    fi
    cert="/etc/letsencrypt/live/$domain/cert.pem"
    if [[ -f "$cert" ]]; then
        if openssl x509 -checkend $((14 * 86400)) -noout -in "$cert" >/dev/null 2>&1; then
            ok "$(t doctor_ssl_ok "$domain")"
        else
            doctor_issue "$(t doctor_ssl_expiring "$domain")"
        fi
    else
        doctor_issue "$(t doctor_ssl_missing "$domain")"
    fi
}

run_doctor() {
    DOCTOR_ISSUES=0
    step "$(t doctor_title)"
    doctor_system
    doctor_panel
    doctor_daemon
    doctor_firewall
    doctor_ssl

    printf '\n'
    if [[ "$DOCTOR_ISSUES" -gt 0 ]]; then
        warn "$(t doctor_issues "$DOCTOR_ISSUES")"
        info "$(t doctor_repair_hint)"
        return 1
    fi
    ok "$(t doctor_healthy)"
    return 0
}

run_repair() {
    if ! panel_native_installed && ! panel_docker_installed &&
        ! daemon_installed wings && ! daemon_installed elytra; then
        warn "$(t msg_nothing_installed)"
        return 0
    fi
    confirm "$(t confirm_repair)" y || return 0
    step "$(t repair_title)"

    local failed=0 php_bin fpm db bin
    if panel_native_installed; then
        info "$(t repair_panel_perms "$PANEL_DIR")"
        mkdir -p "$PANEL_DIR/storage" "$PANEL_DIR/bootstrap/cache" 2>/dev/null || true
        if chown -R "${WEB_USER:-www-data}:${WEB_USER:-www-data}" \
            "$PANEL_DIR/storage" "$PANEL_DIR/bootstrap/cache" 2>/dev/null &&
            chmod -R ug+rwX "$PANEL_DIR/storage" "$PANEL_DIR/bootstrap/cache" 2>/dev/null; then
            ok "$(t repair_perms_ok)"
        else
            warn "$(t repair_perms_failed)"
            failed=1
        fi

        php_bin="$(native_php_bin)"
        if [[ -x "$php_bin" ]] || has_cmd "$php_bin"; then
            info "$(t repair_cache)"
            (cd "$PANEL_DIR" && "$php_bin" artisan optimize:clear >/dev/null 2>&1) ||
                warn "$(t repair_cache_failed)"
        fi

        if has_cmd nginx && ! nginx -t >/dev/null 2>&1; then
            warn "$(t repair_nginx_failed)"
            failed=1
        else
            systemctl reload nginx >/dev/null 2>&1 ||
                systemctl restart nginx >/dev/null 2>&1 || true
        fi

        fpm="$(php_fpm_service)"
        [[ -n "$fpm" ]] && { systemctl restart "$fpm" >/dev/null 2>&1 || failed=1; }
        db="$(db_service || true)"
        if [[ -n "$db" ]]; then
            systemctl start "$db" >/dev/null 2>&1 || failed=1
        fi
        for db in redis-server pyroq; do
            if systemctl cat "$db.service" >/dev/null 2>&1; then
                systemctl restart "$db" >/dev/null 2>&1 || failed=1
            fi
        done
    fi

    if panel_docker_installed; then
        info "$(t repair_docker)"
        (cd "$PANEL_DIR" && docker compose up -d) || failed=1
    fi

    for bin in wings elytra; do
        daemon_installed "$bin" || continue
        info "$(t repair_daemon "$bin")"
        chmod +x "/usr/local/bin/$bin" 2>/dev/null || failed=1
        if [[ -d /etc/pterodactyl ]]; then
            chown root:root /etc/pterodactyl/config.yml 2>/dev/null || true
            chmod 755 /etc/pterodactyl 2>/dev/null || failed=1
            [[ -f /etc/pterodactyl/config.yml ]] &&
                chmod 644 /etc/pterodactyl/config.yml 2>/dev/null || true
        fi
        systemctl restart "$bin" >/dev/null 2>&1 || failed=1
    done

    if [[ "$failed" -ne 0 ]]; then
        warn "$(t repair_failed)"
        return 1
    fi
    ok "$(t repair_done)"
    return 0
}

valid_swap_size() {
    local size="${1:-}" value
    [[ "$size" =~ ^([0-9]+)([MG])$ ]] || return 1
    value="${BASH_REMATCH[1]}"
    [[ "${BASH_REMATCH[2]}" == "G" ]] && value=$((value * 1024))
    ((value >= 128))
}

run_swap() {
    local size="${1:-2G}" mb swap_now
    valid_swap_size "$size" || die "$(t err_swap_size "$size")"

    step "$(t swap_title)"
    swap_now="$(swap_total_mb)"
    if [[ "$swap_now" =~ ^[0-9]+$ ]] && ((swap_now > 0)); then
        info "$(t msg_swap_exists "$(LC_ALL=C free -h 2>/dev/null | awk '/^Swap:/{print $2}')")"
        return 0
    fi

    mb="${size%[MG]}"
    [[ "$size" == *G ]] && mb=$((mb * 1024))
    info "$(t msg_swap_creating "$size")"

    if [[ -e /swapfile ]]; then
        swapoff /swapfile >/dev/null 2>&1 || true
        rm -f /swapfile
    fi
    if ! { has_cmd fallocate && fallocate -l "$size" /swapfile 2>/dev/null; }; then
        if ! dd if=/dev/zero of=/swapfile bs=1M count="$mb" status=none 2>/dev/null; then
            rm -f /swapfile
            die "$(t msg_swap_failed)"
        fi
    fi
    chmod 600 /swapfile || die "$(t msg_swap_failed)"
    if ! mkswap /swapfile >/dev/null 2>&1 || ! swapon /swapfile >/dev/null 2>&1; then
        rm -f /swapfile
        die "$(t msg_swap_failed)"
    fi
    grep -q '^/swapfile ' /etc/fstab 2>/dev/null ||
        printf '/swapfile none swap sw 0 0\n' >>/etc/fstab
    printf 'vm.swappiness=10\n' >/etc/sysctl.d/99-hydrodactyl-swap.conf
    sysctl -q -w vm.swappiness=10 >/dev/null 2>&1 || true
    ok "$(t msg_swap_created "$(LC_ALL=C free -h 2>/dev/null | awk '/^Swap:/{print $2}')")"
}
