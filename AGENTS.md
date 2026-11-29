# AGENTS.md — K8s-One

Cluster Kubernetes **single-node montado à mão** (etcd + apiserver + controller-manager +
scheduler + kubelet + kube-proxy + containerd), empacotado numa imagem Debian mínima e
executado por `docker compose`. Sem k3s/kubeadm/kind. Argo CD faz GitOps do resto.

Documentação canônica: `README.pt-BR.md` (e `README.md`, em inglês — **mantenha os dois em
sincronia**; headings e seções espelham um ao outro). Este arquivo é o resumo operacional
para agentes; quando divergir do README, o README vence e este arquivo deve ser corrigido.

## Regras de ouro (nunca quebrar)

1. **Nada de segredo no Git.** Fontes ficam em `manifests/**/secrets/` e são gitignored.
   `.env`, `kubeconfig*`, `data/`, `backups/`, `*.bak.*` também. Antes de commitar:
   `git status --short` + `git check-ignore -v <arquivo>`.
2. **`manifests/apps/` é gitignored** (apps locais aplicados via bind mount). Não tente
   versionar nada ali.
3. **`data/` casa em qualquer nível** no `.gitignore`. Não crie uma pasta `data/` que
   precise ser versionada — foi por isso que o PostgreSQL mora em `manifests/postgres/` e
   `manifests/data/kustomization.yaml` está vazio (o motivo está comentado lá).
4. **Push na `main` = deploy.** As Applications do Argo CD usam
   `targetRevision: main` + `syncPolicy.automated` (`prune: true`, `selfHeal: true`).
   Manifestos em `manifests/<app>` chegam ao cluster no próximo sync; não há stage.
5. **PVC com dado real** leva `argocd.argoproj.io/sync-options: Prune=false,Delete=false`
   (ver `manifests/postgres/`). Sem isso o prune do Argo apaga volume.
6. **A imagem runtime não tem package manager, `jq` nem Python.** Scripts rodam em
   Debian mínimo: use bash puro, `printf`, `sed`, `kubectl`. Erro de dependência só
   aparece no boot do container.

## Mapa do repositório

```
Dockerfile, docker-compose.yaml     imagem + volumes de estado (./data/*) e manifests (ro)
scripts/entrypoint.sh               PKI, configs, sobe os processos, aplica manifests/built-in
scripts/deploy-apps.sh              kubectl apply -k por domínio (apps, networking, ops, data, platform)
scripts/create-secrets.sh           cria/atualiza Secrets a partir de manifests/**/secrets/
scripts/kt.sh, kt-connect-kubeconfig.sh   ktctl (expor app local no cluster)
configs/containerd-config.toml      runtime runc + cgroupfs + overlayfs
```

Duas formas de entrega — escolha consciente:

| Forma | Onde vive | Como é aplicado |
|---|---|---|
| **Application do Argo CD** (padrão para apps) | `manifests/argocd/<app>/02-application.yaml` + manifestos/chart | `kubectl apply -f` uma vez; depois o Argo sincroniza da `main` |
| **Kustomize por domínio** | `manifests/<domínio>/kustomization.yaml` | `scripts/deploy-apps.sh` (bind mount ro em `/opt/manifests/<domínio>`) |
| **built-in** (núcleo do cluster) | `manifests/built-in/<comp>/` | `scripts/entrypoint.sh` a cada boot |

Montados como bind mount ro em `/opt/manifests/<domínio>`: `built-in`, `apps`, `networking`,
`ops`, `data`, `platform`. `deploy-apps.sh` aplica os domínios `apps`, `networking`, `ops`,
`data`, `platform` (nessa ordem); `built-in` sobe pelo `entrypoint.sh`.
**As outras pastas não são montadas**: `manifests/<app>/` (n8n, postgres, opensearch, …) e
`manifests/argocd/**` são lidas pelo Argo CD **do Git** — só existem no cluster depois do
push na `main`, e um `kubectl apply -k` local nelas não tem nada a ver com o Argo.

## Convenções de arquivo

- **Numeração com prefixo**: `01-pvc.yaml`, `02-deployment.yaml`, `03-service.yaml`,
  `04-certificate.yaml`, `05-ingress.yaml`. Ordem = ordem de leitura.
- **Um namespace por app** de negócio; os de apoio usam `platform`, `data`, `monitoring`,
  `networking`, `argocd`.
- Toda pasta aplicável por kustomize tem `kustomization.yaml` com `resources:`; o Argo CD
  detecta kustomize sozinho.
- **Comentários em português explicando o porquê**, não o quê — é o estilo do repo. Achados
  não óbvios (uma flag que causava loop de redirect, um limite de memória que matava a
  migration, um finalizer que travou o namespace) devem ficar registrados no YAML.
- Ingress em `*.lan` com TLS via cert-manager/mkcert; `ssl-redirect` desligado quando há
  túnel Cloudflare entregando HTTP (evita loop).
- Anote `resources.requests/limits` — o repo faz right-size deliberado de memória
  (`docker-compose.yaml`: `mem_limit: 3g` com `memswap_limit: 3g`, isto é, sem swap).

## Commits

Conventional Commits, escopo = componente, **descrição em português**:

```
feat(9router): migrate AI router from host into cluster via GitOps
fix(cloudflared): liveness em /healthcheck (nao existe /live, dava 404 e reiniciava)
chore(resources): right-size dos limits de memória (reduz o overcommit)
docs(kt-connect): explica como expor uma aplicação local no cluster
```

## Fluxos de trabalho

**Validar antes de commitar** (não existe suíte de testes):

```bash
bash -n scripts/*.sh                      # sintaxe dos scripts
kubectl kustomize manifests/<app>         # render kustomize (offline, sem cluster)
kubectl kustomize manifests/apps | head   # idem para domínios
```

**Aplicar em dev**: `scripts/deploy-apps.sh` (ou `--delete`), `scripts/create-secrets.sh`.
Dentro do container o kubeconfig é `/etc/kubernetes/admin.conf`; no host use `./kubeconfig`.

**Adicionar um app novo** (checklist):
1. `manifests/<app>/` com `00-namespace.yaml` … + `kustomization.yaml` (ou só a pasta com
   kustomization, se o ns já existe).
2. `manifests/argocd/<app>/02-application.yaml` apontando `repoURL`/`path` deste repo,
   `namespace` de destino, `syncPolicy.automated` e `finalizers: [resources-finalizer.argoproj.io]`.
3. Segredos: arquivos em `manifests/argocd/<app>/secrets/` **e** uma chamada em
   `scripts/create-secrets.sh` (use `apply_yaml_secret_in_ns` quando a mesma credencial
   precisa existir em `data` e no ns do app).
4. Rode `scripts/create-secrets.sh` **antes** de aplicar a Application (`existingSecret`).
5. Documente em `README.md` **e** `README.pt-BR.md` (tabela de workloads, tabela de
   secrets, e a seção "Estrutura do Projeto").

**Mudança em `Dockerfile`, `scripts/entrypoint.sh` ou `configs/`** exige
`docker compose build && docker compose up -d` — não é GitOps, é imagem.

## Armadilhas conhecidas

- **`argocd-cm` é recriado a cada boot** (install.yaml upstream). A config de OIDC/RBAC
  vive em `manifests/built-in/argocd/{oidc-patch,rbac-patch}.yaml` e é reaplicada pelo
  entrypoint — não crie Application para isso.
- **`argocd-server` precisa de `--insecure`**: o ingress termina TLS e fala HTTP ao
  backend; sem a flag dá loop 307. O patch é reaplicado no entrypoint.
- **`clientSecret` do OIDC** referencia `$argocd-oidc:...`; o Secret precisa do label
  `app.kubernetes.io/part-of: argocd`, senão a referência é ignorada.
- **Pod CIDR e Service CIDR são acoplados**: `scripts/entrypoint.sh` (`CLUSTER_CIDR`,
  `SERVICE_CIDR`) e o `--set ipam.operator.clusterPoolIPv4PodCIDRList` do Cilium precisam
  concordar; ranges sobrepostos impedem o controller-manager de subir e nada é agendado.
- **Ordem no boot**: built-in (Cilium, CoreDNS, MetalLB, local-path, metrics-server,
  HAProxy ingress, cert-manager) → Argo CD → Applications. Secrets antes das Applications.
- Backups com timestamp (`*.bak.*` e `backups/`) não vão para o Git; não "conserte" isso.

## Orçamento de footprint (medido em 2026-11-29, pós-restart)

O cluster tem **dois tetos independentes** e nenhum é negociável:

| Cgroup | Teto | Em regime | Observação |
|---|---|---|---|
| `system.slice/docker-<id>.scope` (control plane) | `mem_limit: 6g` | ~2,1 GiB | etcd+apiserver+controller-manager+scheduler+kubelet+kube-proxy+containerd |
| `kubepods` (pods) | 5 GiB | 3,3 GiB de working set (4,6 GiB cobrado com cache) | cap aplicado fora do kubelet — ver `configs/limits/` |

Composição do working set dos pods (é este número que decide o que pode ligar):

| Namespace | MiB | Maior consumidor |
|---|---|---|
| `platform` | 2218 | **litellm 1341** · authentik 478 · n8n 326 · 9router 73 |
| `argocd` | 413 | application-controller |
| `kube-system` | 209 | cilium 106 · operator 43 · envoy 20 · coredns 19 |
| `haproxy-controller` | 113 | |
| `networking` | 97 | adguard |
| `metallb-system` | 87 | |
| `cert-manager` | 86 | 3 pods (candidato a sair — `ANALISE-FOOTPRINT.md`) |
| `data` | 78 | postgres 67 |

Regra: **antes de ligar qualquer app, medir**. Um pod novo só entra se
`kubectl top pods -A` continuar com ≥ 500 MiB de folga no `kubepods`. O
`litellm` sozinho come 26% do teto de pods.

## Apps parkeadas (replicas: 0 no Git)

`opensearch`, `opensearch-dashboards`, `odoo`, `pgadmin`, `phoenix`, `headlamp`
(+ seu `oauth2-proxy`), `tileserver`, `naesquina-api` e toda a stack
`kube-prometheus-stack` (prometheus/alertmanager/grafana/kube-state-metrics/
node-exporter/operator) estão **parkeadas**: `replicas: 0`/`enabled: false`
comentado no manifesto, não escala manual. Religar = editar o Git, medir e
só então sincronizar.

## Não faça

- **`kubectl scale` manual.** O estado desejado é o Git. Scale manual é drift que
  o `selfHeal` do Argo reverte (ou que fica invisível e apodrece, como os 11
  Deployments que ficaram 59 dias em 0 sem ninguém saber). Para desligar uma app,
  commite `replicas: 0`.
- Baixar `mem_limit` do container para menos de 6g: em 3g o cgroup bate no teto
  (`memory.events max=1190`, peak 3,0015GiB) e o `kube-controller-manager` — maior
  alocador do boot — morre sem deixar log.
- Trocar `targetRevision: main` para um branch pessoal nas Applications.
- Usar `kubectl delete` em PVC/namespace com dado sem confirmar com o usuário.
- Commitar `data/` (etcd, PKI, kubelet, Ceph) — são chaves e estado do cluster.
- Duplicar credencial em dois Secrets divergentes quando `apply_yaml_secret_in_ns` resolve.
