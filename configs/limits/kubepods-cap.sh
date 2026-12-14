#!/bin/sh
# kubepods-cap.sh — teto do cgroup `kubepods` (os PODS, não o control plane).
#
# POR QUE EXISTE: com `cgroup: host` no docker-compose, o kubelet cria o cgroup
# dos pods na raiz do host (`/sys/fs/cgroup/kubepods`), FORA do cgroup do
# container. Ou seja, o `mem_limit` do compose não alcança os pods: quem limita
# pods é este script. Ele rodava só em /usr/local/sbin, fora do repositório —
# o teto que mais aperta o cluster era invisível para o GitOps e para qualquer
# rebuild. Agora a fonte é aqui (`scripts/apply-limits.sh` instala).
#
# Reaplicado a cada 60s (timer) porque o kubelet recria/reescreve o cgroup
# quando reinicia.
#
# Envelope (Fase 0, desktop-first):
#   control plane 1.0 vCPU / 6 GiB  (docker-compose: cpus/mem_limit)
#   pods          2.8 vCPU / 7.5 GiB (este script)
#   desktop       24 GiB - (6 + 7.5) ≈ 10 GiB
# Compatível com a config do kubelet em scripts/entrypoint.sh, que reserva
# memória para o allocatable reportado dar ~7.7Gi (logo acima deste teto).
#
# POR QUE SUBIU (2026-12-14): com 5 GiB / 1.5 vCPU o `memory.peak` do kubepods
# era EXATAMENTE 5368709120 — ou seja, o cgroup enchia e o kernel matava
# processos dos pods, e o `cpu.max` de 1.5 estrangulava as probes (`ak
# healthcheck`/readiness do litellm estouravam timeout → CrashLoopBackOff em
# loop). 7.5 GiB / 2.8 vCPU cobrem os requests somados (~5.7Gi/2.5) com folga
# para o burst do Prisma/migrations e ainda deixam ~10 GiB para o desktop.
POD_CGROUP=/sys/fs/cgroup/kubepods
[ -d "$POD_CGROUP" ] || exit 0

# CPU: 2.8 vCPU (280000/100000)
if [ -f "$POD_CGROUP/cpu.max" ]; then
  echo "280000 100000" > "$POD_CGROUP/cpu.max" 2>/dev/null || true
fi

# Memory: 7.5 GiB (8053063680 bytes)
if [ -f "$POD_CGROUP/memory.max" ]; then
  echo "8053063680" > "$POD_CGROUP/memory.max" 2>/dev/null || true
fi
