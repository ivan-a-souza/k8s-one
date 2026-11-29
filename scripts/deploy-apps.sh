#!/bin/bash
# deploy-apps.sh — aplica os manifests por domínio do k8s-one (kustomize).
#
# Os manifests vivem em ./manifests/<domínio> e a árvore de cada domínio é
# montada read-only no container em /opt/manifests/<domínio> — NÃO usa docker cp.
#
# Domínio = namespace funcional agregado por kustomization.yaml na raiz da pasta
# (ex.: networking/ agrega adguard; ops/ agrega headlamp+argocd; apps/ = negócio).
#
# Uso:
#   scripts/deploy-apps.sh                 # aplica os domínios na ordem
#   scripts/deploy-apps.sh --delete        # remove (ordem inversa)
#   scripts/deploy-apps.sh --prune         # aplica + apaga o que saiu do Git
#   scripts/deploy-apps.sh apps ops        # só esses domínios
set -euo pipefail

CONTAINER="${K8S_ONE_CONTAINER:-k8s-one}"
KUBECONFIG_IN="/etc/kubernetes/admin.conf"

# Domínios aplicados por kustomize. `data` e `platform` saíram: não têm
# kustomization.yaml (data/ tem `resources: []` de propósito — o PostgreSQL
# mora em manifests/postgres/ por causa do .gitignore; platform/ é o namespace
# agregado das Applications do Argo, não um domínio de kustomize). Ficar
# listando domínio vazio só produzia "skip" silencioso no meio do deploy.
DOMAINS=(apps networking ops)

MODE=apply
KITS=()
for arg in "$@"; do
  case "$arg" in
    --delete) MODE=delete ;;
    --prune)  MODE=prune ;;
    --apply)  MODE=apply ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    -*) echo "ERRO: opção desconhecida: $arg" >&2; exit 2 ;;
    *)  KITS+=("$arg") ;;
  esac
done
[ "${#KITS[@]}" -eq 0 ] && KITS=("${DOMAINS[@]}")

cd "$(dirname "$0")/.."

if ! docker ps --format '{{.Names}}' | grep -qx "$CONTAINER"; then
  echo "ERRO: container '$CONTAINER' não está rodando" >&2
  exit 1
fi

# Fail-fast: domínio sem kustomization é erro de uso, não "nada a fazer".
missing=0
for d in "${KITS[@]}"; do
  if [ ! -f "manifests/$d/kustomization.yaml" ]; then
    echo "ERRO: manifests/$d/kustomization.yaml não existe (domínio inválido?)" >&2
    missing=1
  fi
done
[ "$missing" -eq 0 ] || exit 1

kustom_apply() { # $1 = domínio
  local dir="/opt/manifests/$1"
  echo "Aplicando domínio $1 (kustomize)..."
  docker exec "$CONTAINER" kubectl --kubeconfig="$KUBECONFIG_IN" apply -k "$dir"
}

kustom_delete() { # $1 = domínio
  local dir="/opt/manifests/$1"
  echo "Deletando domínio $1..."
  docker exec "$CONTAINER" kubectl --kubeconfig="$KUBECONFIG_IN" delete -k "$dir" --ignore-not-found
}

# `kubectl apply` não apaga: sem isto, um recurso removido do Git fica vivo no
# cluster para sempre (ver ANALISE-FOOTPRINT.md). Só toca objetos que carregam
# app.kubernetes.io/component=<domínio> e roda com allowlist de tipos.
kustom_prune() { # $1 = domínio
  echo "Podando órfãos do domínio $1..."
  docker exec "$CONTAINER" env \
    MANIFESTS_DIR=/opt/manifests KUBECONFIG="$KUBECONFIG_IN" \
    /scripts/gc-builtin.sh --apply "$1"
}

case "$MODE" in
  delete)
    for d in $(echo "${KITS[@]}" | tr ' ' '\n' | tac); do
      kustom_delete "$d"
    done
    ;;
  apply)
    for d in "${KITS[@]}"; do kustom_apply "$d"; done
    ;;
  prune)
    for d in "${KITS[@]}"; do
      kustom_apply "$d"
      kustom_prune "$d"
    done
    ;;
esac
