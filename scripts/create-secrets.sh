#!/bin/bash
# create-secrets.sh — cria/atualiza os Secrets do cluster a partir dos arquivos
# gitignored em manifests/**/secrets/. Rodar ANTES de aplicar as Applications do
# ArgoCD (os `existingSecret` precisam existir antes do sync).
#
# As fontes NUNCA são commitadas (.gitignore cobre manifests/*/*/secrets/).
#
# Uso:  scripts/create-secrets.sh [--allow-missing]
#
# --allow-missing: tolera fonte ausente (ambiente parcial). SEM a flag, fonte
# ausente é ERRO. Motivo: o script respondia "skip: ... (ausente)" e seguia com
# exit 0 — foi assim que manifests/argocd/vaultwarden/secrets/vaultwarden.env
# desapareceu sem ninguém notar, deixando o rebuild do zero impossível (o
# Secret existia no cluster, a fonte não existia em lugar nenhum).
set -euo pipefail

ALLOW_MISSING=0
for arg in "$@"; do
  case "$arg" in
    --allow-missing) ALLOW_MISSING=1 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "ERRO: opção desconhecida: $arg" >&2; exit 2 ;;
  esac
done

# missing_source: fonte ausente é fatal, a menos que --allow-missing.
missing_source() { # $1 = arquivo
  if [ "$ALLOW_MISSING" -eq 1 ]; then
    echo "skip: $1 (ausente — --allow-missing)"
    return 0
  fi
  echo "ERRO: fonte de Secret ausente: $1" >&2
  echo "      (rode com --allow-missing se este ambiente não tem essa credencial)" >&2
  return 1
}

cd "$(dirname "$0")/.."
KUBECONFIG="${KUBECONFIG:-$PWD/kubeconfig}"
export KUBECONFIG

KC=(kubectl --kubeconfig "$KUBECONFIG")

apply_env_secret() { # $1=namespace $2=secret-name $3=env-file
  local ns=$1 name=$2 file=$3
  if [ ! -f "$file" ]; then
    missing_source "$file"
    return 0
  fi
  echo "Secret $ns/$name <- $file"
  "${KC[@]}" -n "$ns" create secret generic "$name" \
    --from-env-file="$file" --dry-run=client -o yaml \
    | "${KC[@]}" apply -f -
}

apply_yaml_secret() { # $1=yaml-file
  local file=$1
  if [ ! -f "$file" ]; then
    missing_source "$file"
    return 0
  fi
  echo "Secret <- $file"
  "${KC[@]}" apply -f "$file"
}

apply_yaml_secret_in_ns() { # $1=namespace $2=yaml-file (mesmo conteúdo, outro namespace)
  local ns=$1 file=$2
  if [ ! -f "$file" ]; then
    missing_source "$file"
    return 0
  fi
  echo "Secret $ns <- $file"
  # O `namespace:` do manifesto VENCE o -n do kubectl, então ele é reescrito
  # aqui. É o que permite o mesmo arquivo ser a fonte única de uma credencial
  # que precisa existir em dois namespaces (o banco vive em `data`, os
  # consumidores em `platform`) sem virar duas cópias que divergem.
  sed -E "s|^  namespace: .*|  namespace: $ns|" "$file" | "${KC[@]}" apply -f -
}

# authentik — env do app (chaves AUTHENTIK_*)
apply_env_secret platform authentik-config manifests/argocd/authentik/secrets/authentik.env
# authentik — auth do PostgreSQL (chaves postgres-password / password)
apply_yaml_secret manifests/argocd/authentik/secrets/postgresql-auth.yaml
# kube-prometheus-stack — admin do Grafana (chaves admin-user / admin-password)
apply_yaml_secret manifests/argocd/prometheus-stack/secrets/grafana-admin.yaml
# grafana — client OIDC do SSO (chaves GF_AUTH_GENERIC_OAUTH_CLIENT_ID/_SECRET,
# consumidas pelo envFromSecret do chart). Os MESMOS valores estão em
# authentik.env como GRAFANA_OIDC_* — o blueprint registra o client, o Grafana
# o apresenta (uma credencial, dois secrets).
apply_env_secret monitoring grafana-oidc manifests/argocd/prometheus-stack/secrets/grafana-oidc.env
# litellm — env do proxy (OPENAI_API_KEY, LITELLM_SALT_KEY, PROXY_BASE_URL, OIDC)
apply_env_secret platform litellm-env manifests/argocd/litellm/secrets/litellm.env
# litellm — credenciais do PostgreSQL (chaves username / password)
apply_yaml_secret manifests/argocd/litellm/secrets/litellm-db.yaml
# litellm/mesma credencial no ns data: é o script de init do PostgreSQL que cria
# a role com essa senha, e o banco vive em `data` enquanto o proxy vive em
# `platform`. Secret é namespaced, então o MESMO arquivo é aplicado duas vezes —
# uma fonte de verdade só, nunca editar a senha em um lugar e não no outro.
apply_yaml_secret_in_ns data manifests/argocd/litellm/secrets/litellm-db.yaml
# authentik — as mesmas credenciais do banco, agora também no ns data (o
# Secret `authentik-postgresql-auth` continua sendo o que o chart do authentik
# lê via existingSecret; a cópia em `data` é o que o init do PostgreSQL lê).
apply_yaml_secret_in_ns data manifests/argocd/authentik/secrets/postgresql-auth.yaml
# postgres — senha do SUPERUSUÁRIO da instância (chave postgres-password).
# Usada só no POSTGRES_PASSWORD do initdb e em manutenção; nenhuma aplicação a
# recebe.
apply_yaml_secret manifests/argocd/postgres/secrets/postgres-superuser.yaml
# litellm — master key do proxy (chave masterkey)
apply_yaml_secret manifests/argocd/litellm/secrets/litellm-masterkey.yaml
# headlamp — env OIDC da UI (chaves HEADLAMP_CONFIG_OIDC_*)
apply_env_secret ops headlamp-oidc manifests/ops/headlamp/secrets/headlamp-oidc.env
# oauth2-proxy — auth proxy na frente do Headlamp (client + cookie secret)
apply_env_secret ops oauth2-proxy manifests/ops/headlamp/secrets/oauth2-proxy.env

# odoo — credenciais do banco (chaves username / password). O ns `odoo` é
# criado pelo Argo (CreateNamespace) no sync; como o Secret nasce ANTES dele,
# garante-se o ns aqui (idempotente).
"${KC[@]}" create namespace odoo --dry-run=client -o yaml | "${KC[@]}" apply -f -
apply_yaml_secret manifests/argocd/odoo/secrets/odoo-db.yaml
# odoo/mesma credencial no ns data: é o script de init do PostgreSQL que cria
# a role com essa senha (o banco vive em `data`, o app em `odoo`).
apply_yaml_secret_in_ns data manifests/argocd/odoo/secrets/odoo-db.yaml

# n8n — credenciais do banco (chaves username / password). O ns `platform` já
# existe (criado pelo app authentik). O n8n vive em `platform`, o banco em
# `data`: o MESMO arquivo é aplicado nos dois — uma fonte de verdade só (o init
# do postgres cria a role com essa senha).
apply_yaml_secret manifests/argocd/n8n/secrets/n8n-db.yaml
apply_yaml_secret_in_ns data manifests/argocd/n8n/secrets/n8n-db.yaml
# n8n — chave de criptografia das credenciais (chave N8N_ENCRYPTION_KEY).
# Precisa ser ESTÁVEL e ter backup: perder a chave = perder as credenciais.
apply_env_secret platform n8n-secrets manifests/argocd/n8n/secrets/n8n-secrets.env
# n8n — client OIDC do SSO via oauth2-proxy (chaves OAUTH2_PROXY_CLIENT_ID /
# _SECRET / _COOKIE_SECRET). Os MESMOS valores estão em authentik.env como
# N8N_OIDC_* — uma credencial, dois secrets.
apply_env_secret platform oauth2-proxy manifests/argocd/n8n/secrets/oauth2-proxy.env

# cloudflared — credenciais do túnel Cloudflare `k8s-one` (ns networking).
# O `credentials-file` do config.yml (manifests/networking/cloudflared) aponta
# para a chave f5f335c3-...json deste Secret.
apply_yaml_secret manifests/networking/cloudflared/secrets/cloudflared-credentials.yaml

# redis — senha do cache (chave password), lida como REDIS_PASSWORD (requirepass).
apply_yaml_secret manifests/argocd/redis/secrets/redis-auth.yaml
# pgadmin — login inicial (chaves PGADMIN_DEFAULT_EMAIL / PGADMIN_DEFAULT_PASSWORD).
apply_yaml_secret manifests/argocd/pgadmin/secrets/pgadmin-credentials.yaml
# pgadmin — client OIDC do SSO (chaves PGADMIN_OIDC_CLIENT_ID / _SECRET),
# consumido pelo Deployment via secretKeyRef. Os MESMOS valores estão em
# authentik.env como PGADMIN_OIDC_* — o blueprint registra o client, o pgAdmin
# o apresenta (uma credencial, dois secrets).
apply_env_secret data pgadmin-oidc manifests/argocd/pgadmin/secrets/pgadmin-oidc.env
# argocd — client OIDC do SSO (chaves ARGOCD_OIDC_CLIENT_ID / _SECRET). Os
# MESMOS valores estão em authentik.env como ARGOCD_OIDC_*. O Argo CD lê o
# secret pela referência `$argocd-oidc:ARGOCD_OIDC_CLIENT_SECRET` no oidc.config,
# que exige o label `app.kubernetes.io/part-of: argocd` (senão a referência é ignorada).
apply_env_secret argocd argocd-oidc manifests/ops/argocd/secrets/argocd-oidc.env
"${KC[@]}" -n argocd label secret argocd-oidc app.kubernetes.io/part-of=argocd --overwrite

# phoenix — credenciais do banco (username/password) e env do app (PHOENIX_SECRET,
# senha inicial do admin e client OIDC). O ns `platform` já existe. O banco vive
# em `data`, então o MESMO arquivo phoenix-db é aplicado nos dois namespaces: é o
# init do postgres que cria a role com essa senha (uma fonte de verdade só).
apply_yaml_secret manifests/argocd/phoenix/secrets/phoenix-db.yaml
apply_yaml_secret_in_ns data manifests/argocd/phoenix/secrets/phoenix-db.yaml
apply_env_secret platform phoenix-env manifests/argocd/phoenix/secrets/phoenix.env

# Phoenix exige bearer auth também no coletor OTLP. Derivamos uma credencial de
# máquina separada do segredo de sessão; o valor nunca entra no Git e pode ser
# reconstruído a partir da fonte gitignored phoenix.env.
create_phoenix_telemetry_secret() {
  local file=manifests/argocd/phoenix/secrets/phoenix.env session_secret admin_secret
  [ -f "$file" ] || { missing_source "$file"; return 0; }
  session_secret=$(sed -n 's/^PHOENIX_SECRET=//p' "$file" | tail -n 1)
  [ -n "$session_secret" ] || { echo "erro: PHOENIX_SECRET ausente em $file" >&2; return 1; }
  admin_secret=$(printf '%s' "${session_secret}:phoenix-otel-admin-v1" | sha256sum | awk '{print $1}')
  printf 'PHOENIX_ADMIN_SECRET=%s\nOTEL_EXPORTER_OTLP_HEADERS=authorization=Bearer %s\n' "$admin_secret" "$admin_secret" \
    | "${KC[@]}" -n platform create secret generic phoenix-telemetry --from-env-file=/dev/stdin --dry-run=client -o yaml \
    | "${KC[@]}" apply -f -
}
create_phoenix_telemetry_secret

# naesquina-api — env do app (DB_PASSWORD, REDIS_PASSWORD, JWT_SECRET, SMTP, APP_URL).
# Consumido via envFrom pelo Deployment em manifests/apps/naesquina-api. O
# namespace `naesquina` é criado aqui para o Secret existir antes do pod.
"${KC[@]}" create namespace naesquina --dry-run=client -o yaml | "${KC[@]}" apply -f -
apply_env_secret naesquina naesquina-api manifests/apps/naesquina-api/secrets/api.env

echo "OK: secrets aplicados."
apply_env_secret vaultwarden vaultwarden-env manifests/argocd/vaultwarden/secrets/vaultwarden.env
