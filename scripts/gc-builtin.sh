#!/bin/bash
# gc-builtin.sh — o "prune" que o `kubectl apply` não faz.
#
# Por que existe: `kubectl apply` cria e atualiza, mas NUNCA apaga. Todo recurso
# que sai do Git continua vivo no cluster — foi assim que o repo acumulou 164
# ReplicaSets vazios, 20 Services e 36 PrometheusRules órfãos (ver
# ANALISE-FOOTPRINT.md). O `kubectl apply --prune` é Alpha (e nesta versão nem
# aceita --applyset), então o prune é feito aqui: compara o que o kustomize
# RENDERIZA hoje com o que está no cluster carregando a label do kit.
#
# Seguro por construção:
#   - dry-run por padrão (só lista); apaga apenas com --apply
#   - só toca tipos de uma allowlist (nada de PVC, Secret, Namespace, CRD)
#   - só considera objetos com app.kubernetes.io/component=<kit>, label que o
#     próprio kustomization.yaml do kit adiciona
#   - se o render de um kit falhar, o kit é pulado (nunca apaga "por ausência")
#
# Uso:  scripts/gc-builtin.sh [--apply] [kit ...]
#       scripts/gc-builtin.sh                       # todos os kits, dry-run
#       scripts/gc-builtin.sh --apply built-in/cert-manager
set -euo pipefail

cd "$(dirname "$0")/.."

# Dentro do container os kits vivem em /opt/manifests (bind mount ro).
MANIFESTS_DIR="${MANIFESTS_DIR:-/opt/manifests}"
[ -d "$MANIFESTS_DIR" ] || MANIFESTS_DIR="$PWD/manifests"
KUBECONFIG_PATH="${KUBECONFIG:-/etc/kubernetes/admin.conf}"
[ -f "$KUBECONFIG_PATH" ] || KUBECONFIG_PATH="$PWD/kubeconfig"
KC=(kubectl --kubeconfig "$KUBECONFIG_PATH")

APPLY=0
[ "${1:-}" = "--apply" ] && { APPLY=1; shift; }

# Dois templates por um motivo do kubectl: `apply -o go-template` entrega um
# List quando o render tem vários objetos e o objeto cru quando tem um só
# (kit do argocd = só o Namespace); já `get -A -o go-template` SEMPRE entrega
# um List. Usar o template errado imprime "List/-/<no value>" e o script
# passaria a ver 200+ órfãos falsos.
RENDER_TMPL='{{if .items}}{{range .items}}{{.kind}}/{{if .metadata.namespace}}{{.metadata.namespace}}{{else}}-{{end}}/{{.metadata.name}}{{"\n"}}{{end}}{{else}}{{.kind}}/{{if .metadata.namespace}}{{.metadata.namespace}}{{else}}-{{end}}/{{.metadata.name}}{{"\n"}}{{end}}'
ITEMS_TMPL='{{range .items}}{{.kind}}/{{if .metadata.namespace}}{{.metadata.namespace}}{{else}}-{{end}}/{{.metadata.name}}{{"\n"}}{{end}}'

# Tipos que este script pode apagar. PVC/Secret/Namespace/CRD ficam de fora de
# propósito: apagar por engano é irreversível e não é isso que o apply deixa
# órfão no dia a dia.
ALLOWED_KINDS=(Deployment StatefulSet DaemonSet Service ConfigMap ServiceAccount
  Ingress Certificate Issuer ClusterIssuer ServiceMonitor PrometheusRule
  HorizontalPodAutoscaler NetworkPolicy PodDisruptionBudget Role RoleBinding
  ClusterRole ClusterRoleBinding IPAddressPool L2Advertisement)

# Domínios aplicados por kustomize (os mesmos de deploy-apps.sh). `data` e
# `platform` não entram: não são domínios de kustomize (ver deploy-apps.sh).
all_kits() {
  local d
  for d in "$MANIFESTS_DIR"/built-in/*/; do
    [ -f "$d/kustomization.yaml" ] && echo "built-in/$(basename "$d")"
  done
  for d in apps networking ops; do
    [ -f "$MANIFESTS_DIR/$d/kustomization.yaml" ] && echo "$d"
  done
}

# Imprime "<kind>/<ns|-> /<name>" do que está no render.
# Delegar a listagem ao kubectl evita parser de YAML em awk: o render tem
# `name:`/`namespace:` aninhados (roleRef, subjects) que já fizeram este script
# inventar 2 órfãos falsos na primeira versão.
render_set() { # $1 = kit relativo ao MANIFESTS_DIR
  "${KC[@]}" kustomize "$MANIFESTS_DIR/$1" 2>/dev/null \
    | "${KC[@]}" apply --dry-run=client -f - -o go-template="$RENDER_TMPL" \
      2>/dev/null
}

# Imprime o que existe no cluster com a label do kit, nos tipos da allowlist.
# Sem jq: a imagem runtime não tem jq (regra de ouro do repo) — go-template.
# O seletor é só `component`: os valores são únicos por kit e o `part-of` do
# namespace do argocd é `argocd` (usado pelo SSO), não `k8s-one`.
live_set() { # $1 = valor da label component
  local kind
  for kind in "${ALLOWED_KINDS[@]}"; do
    "${KC[@]}" get "$kind" -A \
      -l "app.kubernetes.io/component=$1" \
      -o go-template="$ITEMS_TMPL" \
      2>/dev/null || true
  done
}

KITS=("$@")
if [ "${#KITS[@]}" -eq 0 ]; then
  mapfile -t KITS < <(all_kits)
fi

orphans_total=0
for kit in "${KITS[@]}"; do
  component="${kit#built-in/}"
  if ! render="$(render_set "$kit")" || [ -z "$render" ]; then
    echo "skip: $kit (render vazio ou falhou — não dá para decidir o que é órfão)"
    continue
  fi

  orphans=0
  while IFS= read -r obj; do
    [ -n "$obj" ] || continue
    if ! grep -qxF "$obj" <<<"$render"; then
      kind="${obj%%/*}"; rest="${obj#*/}"; ns="${rest%%/*}"; name="${rest#*/}"
      if [ "$APPLY" -eq 1 ]; then
        echo "apagando: $obj"
        if [ "$ns" = "-" ]; then
          "${KC[@]}" delete "$kind" "$name" --ignore-not-found
        else
          "${KC[@]}" -n "$ns" delete "$kind" "$name" --ignore-not-found
        fi
      else
        echo "órfão:   $obj"
      fi
      orphans=$((orphans + 1))
    fi
  done < <(live_set "$component")

  [ "$orphans" -gt 0 ] && echo "  -> $kit: $orphans órfão(s)"
  orphans_total=$((orphans_total + orphans))
done

echo
if [ "$APPLY" -eq 1 ]; then
  echo "gc-builtin: $orphans_total objeto(s) apagado(s)."
else
  echo "gc-builtin: $orphans_total objeto(s) órfão(s) (dry-run — use --apply)."
fi
