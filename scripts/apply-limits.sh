#!/bin/bash
# apply-limits.sh — instala/reaplica o teto do cgroup dos PODS no host.
#
# O kubelet roda com `cgroup: host` (ver docker-compose.yaml), então os pods
# vivem em /sys/fs/cgroup/kubepods na raiz do host, FORA do cgroup do container
# — o `mem_limit` do compose não os alcança. Quem limita os pods é o script
# configs/limits/kubepods-cap.sh, reaplicado pelo timer kubepods-cap.timer.
#
# Uso (no HOST, precisa de root):
#   sudo scripts/apply-limits.sh            # aplica os caps agora (uma vez)
#   sudo scripts/apply-limits.sh --install  # instala/atualiza a unit + timer
#   sudo scripts/apply-limits.sh --status   # mostra o estado atual
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$HERE/configs/limits/kubepods-cap.sh"
DEST=/usr/local/sbin/kubepods-cap.sh
UNIT=/etc/systemd/system/kubepods-cap.service
TIMER=/etc/systemd/system/kubepods-cap.timer

[ -f "$SRC" ] || { echo "ERRO: $SRC não existe" >&2; exit 1; }

show_status() {
  echo "memory.max = $(cat /sys/fs/cgroup/kubepods/memory.max 2>/dev/null || echo '?') (7.5 GiB = 8053063680)"
  echo "memory.current = $(cat /sys/fs/cgroup/kubepods/memory.current 2>/dev/null || echo '?')"
  echo "cpu.max = $(cat /sys/fs/cgroup/kubepods/cpu.max 2>/dev/null || echo '?') (2.8 vCPU = 280000 100000)"
  systemctl is-active kubepods-cap.timer >/dev/null 2>&1 \
    && echo "timer: ativo" || echo "timer: INATIVO"
}

install_units() {
  [ "$(id -u)" -eq 0 ] || { echo "ERRO: rode com sudo" >&2; exit 1; }
  install -m 0755 "$SRC" "$DEST"
  cat > "$UNIT" <<'EOF'
[Unit]
Description=Apply CPU/memory caps to the Kubernetes pods cgroup
After=docker.service
Wants=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/kubepods-cap.sh

[Install]
WantedBy=multi-user.target
EOF
  cat > "$TIMER" <<'EOF'
[Unit]
Description=Reapply CPU/memory caps to the Kubernetes pods cgroup

[Timer]
OnBootSec=45s
OnUnitActiveSec=60s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now kubepods-cap.timer
  systemctl start kubepods-cap.service
  echo "instalado: $DEST + $(basename "$UNIT") + $(basename "$TIMER")"
  show_status
}

case "${1:-}" in
  --install) install_units ;;
  --status)  show_status ;;
  '')
    [ "$(id -u)" -eq 0 ] || { echo "ERRO: rode com sudo (ou use --status)" >&2; exit 1; }
    sh "$SRC"
    show_status
    ;;
  *) echo "ERRO: opção desconhecida: $1" >&2; exit 2 ;;
esac
