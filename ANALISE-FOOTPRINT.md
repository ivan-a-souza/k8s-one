# Análise: padrões ruins, lixo e tuning de footprint

Levantamento feito em 2026-11-29 contra o repositório **e** o cluster em execução
(container `k8s-one`, nó v107d, Kubernetes v1.36.0, containerd 1.7.27).

Cada número abaixo saiu de execução real (`docker exec`, `kubectl get -o json`,
cgroupfs), não de estimativa. O que é inferência está marcado como tal.

---

## 0. TL;DR

O cluster hoje não está lento por falta de tuning: **está quebrado**. O
`kube-controller-manager` está morto desde o boot e ninguém percebeu, porque o
entrypoint não supervisiona os processos que sobe. Sem ele não há reconciliação
de Deployment, nem GC, nem atualização de Endpoints — e é isso que explica os 30
pods zumbis, os 11 Deployments em `0/0`, o CoreDNS ausente e todos os
`CrashLoopBackOff` que parecem problema de app.

Depois de consertar isso, o footprint tem três alavancas reais: **Cilium**
(~438 MiB), **stack morto que continua no etcd** (~60 objetos + 1,8 GiB de disco)
e **WAL do etcd sem compaction** (428 MiB).

---

## 1. Estado atual (medido)

### Nó e container

| Item | Valor |
|---|---|
| Host | 4 vCPU, 23 GiB RAM, `/home` em **90%** (38 GiB livres de 380 GiB) |
| Container `k8s-one` | `mem_limit: 3g` (sem swap), `cpus: 1.0`, uso real **1,70 GiB (57%)** |
| Allocatable reportado ao scheduler | **3 CPU / 8,2 GiB** |
| Cgroup `kubepods` (host) | `memory.max` **5 GiB**, atual 1,96 GiB, **pico 4,13 GiB** |
| Soma de requests dos 47 pods | **3,38 GiB / 835m** |
| PODs reais (soma de RSS dos cgroups) | **982 MiB** |
| Pods no cluster | 47, dos quais **30 não estão Running** (Completed / Unknown / Error) |

Três números que não conversam: o kubelet anuncia 8,2 GiB, o cgroup dos pods
permite 5 GiB e o pico já foi **4,13 GiB** — a 870 MiB do teto, com apenas
1,7 GiB de control plane disponível num cap de 3 GiB.

### Objetos acumulados no etcd

| Recurso | Total | Observação |
|---|---|---|
| ReplicaSets | **183** | **164 com 0 réplicas** |
| Pods | 47 | 30 zumbis (alguns de 59 dias) |
| Deployments | 38 | **11 em `0/0`** (escalados à mão) |
| Services / EndpointSlices | 53 / 53 | ~20 só da stack de monitoring desligada |
| ClusterRoles / CRBs | **100 / 78** | custo fixo de Cilium+Argo+cert-manager+MetalLB+prometheus-operator |
| ConfigMaps / Secrets / SAs | 85 / 70 / 85 | |
| PrometheusRules / ServiceMonitors | **36 / 15** | Prometheus está em 0 réplicas: são objetos mortos |
| Ingress / Certificates | 18 / **14** | 7 ingresses apontam para apps em 0 réplicas |
| etcd `db` / **WAL** / total | 56 MB / **428 MB** / 466 MB | sem `auto-compaction` |

### Disco

| Path | Tamanho |
|---|---|
| `/var/lib/containerd` | **12 GiB** (2,7 content + **9,4 snapshots**), 70 imagens |
| `/opt/local-path-provisioner` | 11 GiB — postgres **7,9 GiB**, prometheus **1,8 GiB**, adguard-work 592 MiB |
| `/var/lib/etcd` | 466 MiB (**428 MiB é WAL**) |
| Imagem `k8s-one` | 868 MB |
| `backups/` no repo | 112 MiB (gitignored, mas mora dentro do projeto) |

---

## 2. P0 — o que está quebrado agora

### 2.1 `kube-controller-manager` não está rodando

```
$ docker exec k8s-one ...  # varredura de /proc
VIVO: containerd pid=26
VIVO: etcd pid=490
VIVO: kube-apiserver pid=507
VIVO: kube-scheduler pid=524
VIVO: kubelet pid=536
VIVO: kube-proxy pid=539
```

Seis processos; o controller-manager **não está entre eles**. O log do boot diz:

```
[k8s-one] 17:21:19 Starting kube-controller-manager...
[k8s-one] 17:21:19 kube-controller-manager started.
I1019 17:21:19.386247 842 repairip.go:210] Starting ipallocator-repair-controller
```

…e nada mais, nunca. O binário existe em `/usr/local/bin`, então foi morte
silenciosa logo após o start.

Consequências (todas verificáveis):

- **Endpoints congelados**: `svc/postgres` aponta para `192.168.0.81`, mas o pod
  roda em `192.168.0.209`. Quem tenta `postgres.data.svc.cluster.local` fala com
  um IP morto → é exatamente o `getaddrinfo EAI_AGAIN` / `i/o timeout` do n8n,
  litellm e oauth2-proxy.
- **CoreDNS não existe**: `kubectl get pod -l k8s-app=kube-dns` devolve lista
  vazia, mas o Deployment continua marcado `1/1` (ninguém reconcilia). Sem pod de
  DNS, todo nome dentro do cluster falha.
- **Nada é recriado**: pod que morre não volta. É por isso que 11 Deployments
  estão em 0 réplicas e continuam assim mesmo com `selfHeal: true` no Argo.
- **Sem GC**: 30 pods zumbis e 164 ReplicaSets vazios nunca são coletados.

### 2.2 Nenhum componente de controle é supervisionado

`scripts/entrypoint.sh`, `main()`:

```bash
apply_manifests &
APPLY_PID=$!
wait "${PIDS[@]}"     # <- espera TODOS terminarem; um morto não derruba nada
```

`wait` com múltiplos PIDs só retorna depois que todos terminam. Com `set -e`, a
morte de **um** filho não faz o script sair, não loga, não reinicia o processo e
não reinicia o container. O cluster pode ficar com meio control plane de pé por
dias — foi o que aconteceu.

### 2.3 Cilium em estado inconsistente

`daemonset/cilium` reporta `desired=0` enquanto três pods de Cilium rodam
(agent 43h, operator `0/1`, envoy). O entrypoint decide reinstalar com base em
`cilium_healthy`, mas o DS diz que não quer nenhum pod — a lógica de saúde e o
estado real divergiram. Com `kubeProxyReplacement=false` e o kube-proxy vivo,
as regras iptables existem e a DNAT do `10.96.0.1` está lá; o buraco é de
endpoints, não de kube-proxy.

### 2.4 Restart loops que são sintoma, não causa

| Pod | Restarts | Último estado |
|---|---|---|
| `metallb/speaker` | **150** | Unknown, exit 255 |
| `node-exporter` | **105** | Unknown, exit 255 |
| `cert-manager` | **72** | leader election → `dial tcp 10.96.0.1:443: i/o timeout` |
| `metrics-server` | **70** | panic: configmap `extension-apiserver-authentication` inacessível |
| `authentik-worker` | 28 | 338 eventos `Unhealthy` |
| `vaultwarden` | 43 | `Unhealthy` (227 eventos) |
| `9router` | 42 | `Unhealthy` (312 eventos) |

`metrics-server` em `CrashLoopBackOff` há 70 restarts é também a razão de
`kubectl top` responder `Metrics API not available` — hoje **não há medição de
consumo do cluster**.

---

## 3. Padrões ruins no código e nos manifestos

### entrypoint.sh (919 linhas, um arquivo só)

1. **Sem supervisão** (§2.2). Correção mínima: `wait -n` + `trap`, saindo com
   erro para o `restart: unless-stopped` do compose fazer o trabalho.
2. **Saída mascarada em quase todo apply**: `kc apply ... | tail -6`,
   `|| true`, `|| log "WARN..."`. O boot termina "READY" independentemente do que
   falhou. Não há verificação final de sanidade (ex.: `kubectl get --raw
   /readyz`, contagem de pods Running, EndpointSlice preenchido).
3. **`kubectl apply` sem `--prune`**: remover um recurso do Git nunca o remove do
   cluster. É a origem dos 164 RS vazios, dos 20 Services e dos 51
   PrometheusRules/ServiceMonitors órfãos.
4. **Argo CD instalado da internet a cada boot**:
   `apply -f https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml`
   — adiciona dependência de rede e ~30-60 s ao boot, e não é reproduzível
   (o `ARGO CD_VERSION` vem do `.env`). Vendorizar o arquivo ou instalar uma vez.
5. **CRDs vendorizados reaplicados a cada boot**: `cert-manager/00-crds.yaml`
   tem 1.268 linhas (1,2 MB) e `metallb/00-crds.yaml` 76 KB. Depois de
   instalados, não precisam ser reaplicados; só o `apply -k` dos recursos.
6. **Assimetria de parametrização**: Argo por env var, Cilium hardcoded
   (`--version v1.19.5`), cert-manager fixo em `v1.21.1`.
7. **Sleeps**: `grace_tries=24 × 10s` (até 4 min esperando Cilium) + `sleep 10`
   três vezes no final + `rollout status --timeout=180s` do cert-manager.
8. **Dois estilos de apply misturados** (`apply -f dir`, `apply -f arquivo`,
   `apply -k dir`) sem regra: `built-in/coredns` e `built-in/haproxy-ingress` vão
   por `-f dir`, `local-path` e `metallb` por `-k`.

### Entrega de workloads: duas fontes de verdade, nenhuma completa

| Origem | Estado |
|---|---|
| Argo CD (14 Applications) | `argocd-server`, `repo-server`, `redis`, `dex`, `applicationset`, `notifications` em `0/0`; sync `Unknown` em **todas** as apps |
| `deploy-apps.sh` (kustomize) | 5 domínios, 2 mortos (ver abaixo) |
| `kubectl scale` manual | 11 Deployments em 0 réplicas |

O `kubectl scale` manual é o pior dos três: assim que o Argo voltar a
sincronizar (`selfHeal: true`, `prune: true`), ele **desfaz** o scale — e o
footprint "economizado" volta de uma vez.

### Domínios mortos no `deploy-apps.sh`

```bash
DOMAINS=(apps networking ops data platform)
```

- `manifests/platform/` está **vazia** (nem `kustomization.yaml` existe).
- `manifests/data/kustomization.yaml` tem `resources: []`.
- Ambas imprimem `skip: ... (sem kustomization)` e seguem. Duas de cinco entradas
  são decoração.

### `manifests/apps/` (gitignored + bind mount)

- `alpha-web/` e `naesquina-meuponto/` são **só um `04-ingress.yaml` cada**, e os
  backends (`alpha-web`, `meuponto`) não existem como Service → ingresses para o
  vazio.
- Por ser gitignored, não há histórico: drift invisível, e o `AGENTS.md` agora
  documenta isso.

### `create-secrets.sh`

- Falha silenciosa: `skip: <arquivo> (ausente)` seguido de `exit 0`. Hoje
  `manifests/argocd/vaultwarden/secrets/vaultwarden.env` **não existe** e o
  script passa reto. O Secret existe no cluster (criado no passado), mas a fonte
  está perdida: **um rebuild do zero não sobe o Vaultwarden**.
- Cada Secret é cabeado à mão, linha por linha — e a única checagem é a tabela
  do README.

### Imagens

- `:latest` → `ghcr.io/headlamp-k8s/headlamp:latest`, `maptiler/tileserver-gl-light:latest`.
- Sem tag → `image: busybox` (initContainer do local-path).
- Sem patch pinado → `redis:8-alpine`, `odoo:19.0`, `nginx:alpine` (4×).
- Do lado bom: `vaultwarden`, `metrics-server`, `haproxy`, `9router` já usam
  digest (`@sha256:`).

### Probes

338 eventos `Unhealthy` (authentik-worker), 312 (9router), 265
cert-manager-webhook, 227 (vaultwarden) e 43 restarts seguidos indicam
`initialDelaySeconds`/`periodSeconds`/`timeoutSeconds` calibrados para máquina
ociosa. Num nó com 1 vCPU para o control plane, liveness de 3 s vira restart loop.

### Configuração que mora fora do repositório

`docker-compose.yaml` cita `kubepods-cap.service/timer` como o dono do teto de
5 GiB dos pods. Esse arquivo **não existe no repo** — o limite que mais aperta o
cluster é gerenciado por algo não versionado, invisível para o GitOps e para
qualquer rebuild.

---

## 4. Tuning de performance

### 4.1 etcd — o ganho mais desproporcional

Flags atuais (lidas do log de boot): `auto-compaction-retention=0s`,
`snapshot-count=100000`, `quota-backend-bytes=2 GiB`, `max-wals=5`.

Adicionar em `start_etcd()`:

```bash
--auto-compaction-mode=periodic
--auto-compaction-retention=1h
--snapshot-count=10000
--quota-backend-bytes=536870912
```

Depois, uma vez, para devolver o espaço já ocupado:

```bash
docker exec k8s-one sh -c '
  E="etcdctl --endpoints=https://127.0.0.1:2379 \
     --cacert=/etc/kubernetes/pki/etcd/ca.crt \
     --cert=/etc/kubernetes/pki/etcd/server.crt \
     --key=/etc/kubernetes/pki/etcd/server.key"
  $E compact $($E endpoint status -w json | jq -r ".header.revision")
  $E defrag'
```

Efeito esperado: WAL 428 MiB → dezenas de MiB, e o `db` para de crescer sem
limite (`defrag` bloqueia o etcd por alguns segundos — fazer com cluster parado
de preferência).

### 4.2 kubelet (`write_kubelet_config`)

```yaml
maxPods: 40                    # hoje: 110 (default)
terminatedPodGCThreshold: 20   # mata os zumbis sozinho
imageGCHighThresholdPercent: 70
imageGCLowThresholdPercent: 50
imageMinimumGCAge: 2h
serializeImagePulls: false
evictionHard:
  memory.available: 512Mi      # coerente com o cap real
```
Argumento do binário: `--serialize-image-pulls=false` e
`--eviction-pressure-transition-period=30s`.

### 4.3 Capacidade reportada × realidade

O kubelet lê `MemTotal` do **host** (23 GiB) e por isso anuncia 8,2 GiB
allocatable, mesmo com cap real de 5 GiB nos pods. Reservas atuais:
`systemReserved.memory: 12Gi` + `kubeReserved.memory: 2Gi` + `evictionHard: 1Gi`.

Se a intenção é "pods ≤ 5 GiB", a conta tem que ser feita ao contrário:
`systemReserved.memory` = `23.2 - 5 - margem`. Escolher **um** dono do número
(kubelet reservas **ou** `kubepods-cap` **ou** `mem_limit`) — hoje há três, e o
`enforceNodeAllocatable: [pods]` disputa com o cap externo.

### 4.4 kube-apiserver / controller-manager / scheduler

```
kube-apiserver:            --profiling=false --event-ttl=1h --max-requests-inflight=200
kube-controller-manager:   --terminated-pod-gc-threshold=20 --concurrent-gc-syncs=2
                           --concurrent-deployment-syncs=2 --node-monitor-period=20s
kube-scheduler:            (nenhum; default serve num nó único)
```

### 4.5 containerd (`configs/containerd-config.toml`)

```toml
[plugins."io.containerd.grpc.v1.cri".containerd]
  discard_unpacked_layers = true     # não guarda layer descompactada além do snapshot
[plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc.options]
  SystemdCgroup = false              # mantém: o driver é cgroupfs
```
Some ~1-2 GiB de store no longo prazo. Complemento manual:
`ctr -n k8s.io images prune --all` (só imagens sem uso) ou remover as stacks
desligadas do store (opensearch 3.x, odoo, phoenix, tileserver, headlamp, nginx,
node, yq, alpine/git) — estimativa de **3-4 GiB**.

### 4.6 Cilium — 438 MiB dos 982 MiB de pods

| Pod | RSS |
|---|---|
| `cilium-dfc9g` (agent) | **360 MiB** |
| `cilium-operator` | 52 MiB (e `0/1` not-ready) |
| `cilium-envoy` | 26 MiB |

Para um cluster de **um nó** isso é caro. Duas saídas:

- **Barato**: `--set envoy.enabled=false --set hubble.enabled=false
  --set operator.replicas=1` e fixar `resources.requests.memory: 96Mi`
  (limite 384Mi) no DS — hoje o DS **não tem nenhum `resources`**.
- **Radical**: trocar por CNI `bridge` + `host-local` + kube-proxy (que já está
  rodando e já tem todas as regras). Economia de ~400 MiB e de um DS inteiro.
  Perde-se NetworkPolicy L3/L4 (há 7 hoje — verificar se alguma importa).

### 4.7 Argo CD

14 Applications com refresh default (3 min) para um cluster que sincroniza raras
vezes. Se mantiver: `timeout.reconciliation: 5m` no `argocd-cm` e desligar
`dex` (SSO é OIDC nativo), `notifications-controller` e
`applicationset-controller` (não há ApplicationSet) → -3 Deployments, ~150 MiB.
O controller sozinho consome **117 MiB** em idle.

### 4.8 Componentes com papel duplicado

- **Dois roteadores de LLM**: `9router` (request 512 MiB, imagem 289 MiB) e
  `litellm` (request **1 GiB** ×2 pods históricos, imagem 572 MiB) no mesmo
  namespace `platform`. Consolidar libera ~1 GiB de request.
- **Dois oauth2-proxy**: `ops/oauth2-proxy` (Headlamp) e `platform/oauth2-proxy`
  (n8n) — mesmo padrão, dois Deployments e dois conjuntos de Secrets.
- **Dois DNS**: AdGuard (109 MiB + 592 MiB de disco) e CoreDNS (com bloco
  `hosts` para `*.lan`). Se o AdGuard só existe para a LAN, ele é candidato a
  sair do cluster.
- **cert-manager inteiro** (3 pods + 1 conjunto de CRDs de 1,2 MB + 14
  `Certificate`) para emitir certificados de uma CA mkcert **local e estática**.
  Vira Secret TLS gerado uma vez (`mkcert -cert-file ...`) → -3 pods, -1 CRD
  set, -14 CRs, e some um CrashLoopBackOff de 59 dias.

### 4.9 Stack de monitoring

`kube-prometheus-stack` está em 0 réplicas (Prometheus, Alertmanager, Grafana,
operator, kube-state-metrics desligados), mas continua no etcd com **36
PrometheusRules, 15 ServiceMonitors, ~20 Services, 4 CRDs e 1,8 GiB de TSDB**.
Ou religa (e custa ~1 GiB de RAM), ou remove a Application + os CRDs e apaga o
PVC. Estado atual é o pior dos dois mundos: paga o custo e não tem a métrica —
`kubectl top` inclusive não funciona.

---

## 5. Lixo a remover

### No repositório / working tree

| Item | Ação |
|---|---|
| `manifests/_discarded/` (2 apps nginx, untracked) | mover para `backups/` ou apagar |
| `manifests/platform/` (vazia) | remover do `DOMAINS` do `deploy-apps.sh` |
| `manifests/data/kustomization.yaml` (`resources: []`) | idem |
| `manifests/apps/alpha-web/`, `naesquina-meuponto/` | só ingresses órfãos — apagar ou completar |
| `docker-compose.yaml.bak.2026*` (3), `kubeconfig.bak.2026*` | `backups/` (fora do repo idealmente) |
| `backups/` (112 MiB) | mover para fora do projeto; contém PKI e kubeconfig |
| `.claude/settings.local.json` | decidir se fica |
| `manifests/argocd/*/secrets/*.bak.*` (5 do authentik) | apagar (credenciais antigas) |

### No cluster

```bash
# pods zumbis
kubectl get pods -A --no-headers | awk '$4=="Completed"||$4=="Error"||$4=="Unknown"{print $1, $2}' \
  | xargs -r -n2 kubectl delete pod --grace-period=0 --force

# ReplicaSets vazios (164)
kubectl get rs -A -o json | jq -r '.items[] | select(.status.replicas==0 and .spec.replicas==0)
  | "\(.metadata.namespace) \(.metadata.name)"' | xargs -r -n2 kubectl delete rs

# ServiceMonitors / PrometheusRules órfãos (se o stack não volta)
kubectl delete servicemonitor,prometheusrule --all -n monitoring

# imagens não usadas
docker exec k8s-one ctr -n k8s.io images prune --all
```

---

## 6. Plano sugerido (ordem de execução)

**Fase 0 — estancar (30 min)**
1. `docker compose restart` para o boot recuperar o controller-manager, depois
   `kubectl get pods -A` e **conferir que os 6 binários estão vivos** antes de
   subir apps.
2. Conferir `kubectl get endpointslices -A` preenchido e CoreDNS com pod.
3. Corrigir o entrypoint: `wait -n` + `trap` para que a morte de qualquer
   componente derrube o container (`restart: unless-stopped` assuma).
4. Remover os 30 pods zumbis e 164 RS.
5. Trocar `kubectl scale` manual por decisão versionada (replicas no Git ou
   `Application` pausada) — senão o Argo reverte e o footprint volta.
6. Decidir o dono do teto de memória e documentar em `kubepods-cap` versionado.

**Fase 1 — lixo (1 h)**
7. Podar `manifests/_discarded`, `platform/`, `data/`, apps órfãos, `*.bak.*`.
8. Recuperar `vaultwarden.env` do cluster:
   `kubectl -n vaultwarden get secret vaultwarden-env -o jsonpath='{.data}'` e
   regravar o arquivo; tornar `create-secrets.sh` fail-fast em arquivo ausente.
9. Remover imagens não usadas e stacks mortas do containerd.
10. Commitar o `AGENTS.md` + esta análise.

**Fase 2 — tuning (2-3 h)**
11. etcd: compaction + `defrag` + flags novas.
12. kubelet: `maxPods`, GC de pods/imagens, `serializeImagePulls`.
13. containerd: `discard_unpacked_layers`.
14. Cilium: `resources` no DS + desligar envoy/operator extra (ou trocar de CNI).
15. Argo: `timeout.reconciliation` + desligar dex/notifications/applicationset.
16. Probes: `initialDelaySeconds` mínimo de 30 s e `failureThreshold: 5` nos apps
    pesados (authentik, 9router, litellm, vaultwarden).

**Fase 3 — arquitetura (decisão, não código)**
17. Argo CD **ou** `deploy-apps.sh`, não os dois.
18. cert-manager → Secrets TLS estáticos (mkcert).
19. 9router **ou** litellm; AdGuard dentro **ou** fora do cluster.
20. monitoring: religar com `retention 3d`/`retentionSize 1Gi`/`scrapeInterval 60s`
    ou remover por completo.

---

## 7. Ganho estimado

| Alavanca | RAM (requests) | Disco | Objetos |
|---|---|---|---|
| Cilium enxuto (ou CNI bridge) | −300 a −438 MiB | ~400 MiB (imagens) | −2 pods |
| métricas do cert-manager → TLS estático | −96 MiB | — | −3 pods, −14 CRs, 1 CRD set |
| 9router × litellm (consolidar) | −512 MiB a −1 GiB | ~300 MiB | −1 Deployment |
| Argo: dex/notifications/applicationset off | −150 MiB | — | −3 Deployments |
| AdGuard para fora do cluster | −109 MiB | −592 MiB | −2 PVC |
| monitoring desligado → remoção limpa | (já 0) | **−1,8 GiB** | −51 objetos, ~20 Services |
| etcd compaction + defrag | — | **−380 MiB** | — |
| imagens/RS/pods zumbis | — | **−3 a −4 GiB** | −164 RS, −30 pods |
| **Total** | **−1,1 a −1,9 GiB** (de 3,38 GiB) | **−6,5 a −7,5 GiB** | **−250 objetos** |

Isso devolve folga para o pico de 4,13 GiB nunca mais chegar perto do cap, e
libera o `/home` (hoje 90%) — que é o risco operacional mais concreto: com 38 GiB
livres, um `containerd` sem GC e imagens `:latest` pode encher o disco e derrubar
o cluster inteiro.
