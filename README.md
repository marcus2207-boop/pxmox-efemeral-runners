# pxmox-efemeral-runners

Reużywalna platforma efemerycznych GitHub Actions runnerów opartych o Proxmox LXC.
Jeden zestaw skryptów obsługuje wiele repozytoriów — każde repozytorium to oddzielny profil konfiguracyjny i instancja systemd.

---

## Jak to działa

### Flow jednego cyklu pollera

```
systemd timer (co 15 s, per profil)
  └─ poll-and-spawn.sh
       ├─ [per-profile lock]   — nie dopuszcza dwóch instancji tego samego profilu
       ├─ cleanup-stale-runners.sh  — usuwa zombie LXC i stale rejestracje
       └─ [global lock]        — serializuje decyzję o spawnowaniu między profilami
            ├─ count_all_active_runners()   — liczy WSZYSTKIE running LXC (VMID 2000–2999)
            ├─ queued_matching_jobs()       — sprawdza kolejkę GitHub API tego repo
            └─ spawn-runner.sh --count N   — klonuje template, rejestruje runner, startuje
                 └─ watch-runner.sh (detached)  — czeka na zakończenie joba, niszczy LXC
```

### Globalny limit runnerów (`GLOBAL_MAX_RUNNERS`)

Wszystkie profile na hoście dzielą jeden wspólny limit. Licznik jest oparty na
`pct list` (nie na plikach stanu), więc jest niezawodny nawet przy wielu profilach.

```
Przykład: GLOBAL_MAX_RUNNERS=2, dwa repozytoria

Scenariusz A — tylko repo-1 ma joby:
  repo-1 poller: global=0, slots=2, queue=2  → spawni 2 runnery dla repo-1
  repo-2 poller: global=0, queue=0           → "no queued jobs", nic nie robi

Scenariusz B — oba repozytoria mają joby:
  repo-1 poller (dostaje global lock pierwszy):
    global=0, slots=2, queue=2 → spawni 2
  repo-2 poller (global lock zajęty):
    → "Another profile evaluating capacity; skipping this tick"
  Po zakończeniu runnera repo-1: global=1, slots=1
  repo-2 poller (następny tick):
    global=1, slots=1, queue=X → spawni 1
```

Sloty nigdy nie są marnowane — kto ma joby, ten dostaje miejsce.

### Izolacja runnerów per repozytorium

Każdy profil rejestruje runnery we własnym repozytorium GitHub
(`/repos/{owner}/{repo}/actions/runners`). Runner zarejestrowany dla
`ai-tenders` nie może odebrać joba z `ai-tenders-user-service` i odwrotnie.
Routing odbywa się przez etykiety (labels) w definicji `runs-on`.

---

## Wymagania wstępne

- Proxmox VE ≥ 8 z dostępem SSH jako `root`
- Debian 12 (`debian-12-standard_12.7-1_amd64.tar.zst`) dostępny w lokalnym storage
- GitHub Personal Access Token z zakresem `repo` (dla osobistego konta)
  lub `admin:org` → `manage_runners:org` (dla organizacji)
- Storage dla LXC runnerów (zalecany: RAM-backed lub `local-lvm`)
- Opcjonalnie: dedykowany storage dla pip cache

---

## Pierwsze uruchomienie (jednorazowo na hoście)

### 1. Skopiuj repozytorium na hosta Proxmox

```bash
# z MacBooka / stacji roboczej
rsync -avz --exclude=.git \
  /path/to/pxmox-efemeral-runners/ \
  root@<PROXMOX_IP>:/opt/pxmox-efemeral-runners/

# lub bezpośrednio na hoście
git clone https://github.com/<owner>/pxmox-efemeral-runners.git \
  /opt/pxmox-efemeral-runners
```

### 2. Zainstaluj hosta (systemd units + katalogi)

```bash
cd /opt/pxmox-efemeral-runners
bash scripts/gha-runners/install-host.sh
systemctl daemon-reload
```

Skrypt tworzy:
- `/etc/pxmox-ephemeral-runners/` — katalog na pliki profili
- `/root/.config/pxmox-ephemeral-runners/` — katalog na sekrety (token, docker auth)
- `/etc/systemd/system/pxmox-ephemeral-runners@.service` / `.timer` — generyczne instance units

### 3. Zapisz GitHub token

```bash
echo -n "<YOUR_GITHUB_TOKEN>" > /root/.config/pxmox-ephemeral-runners/github-token
chmod 0600 /root/.config/pxmox-ephemeral-runners/github-token
```

Opcjonalnie — Docker registry auth:

```bash
# skopiuj config.json z autoryzacją do prywatnego registry
cp ~/.docker/config.json /root/.config/pxmox-ephemeral-runners/docker/config.json
chmod 0600 /root/.config/pxmox-ephemeral-runners/docker/config.json
```

### 4. Zbuduj LXC template (jednorazowo, ~20–40 min)

```bash
# sprawdź czy template już istnieje
pct status 9001 2>/dev/null && echo "EXISTS — pomiń" || echo "NOT FOUND — buduj"

# pobierz ostemplate jeśli brak
pveam update
pveam download local debian-12-standard_12.7-1_amd64.tar.zst

# zbuduj template
CONFIG_FILE=/etc/pxmox-ephemeral-runners/<pierwszy-profil>.env \
  bash scripts/gha-runners/build-template.sh --template-id 9001
```

Template zawiera: Debian 12, Docker CE, GitHub Actions runner, Python, Node,
pre-pulled Docker images (`python:slim`, `postgres:alpine`, `redis:alpine`, Trivy, Gitleaks).
Token ani checkout repo NIE trafiają do template — są wstrzykiwane przy spawnowaniu.

### 5. Opcjonalnie: pip cache

```bash
mkdir -p /mnt/pxmox-ephemeral-runners/pip
chmod 0755 /mnt/pxmox-ephemeral-runners/pip
```

---

## Zarządzanie profilami

### Dodanie nowego repozytorium

Każde repozytorium = jeden plik `.env`. Zero zmian w kodzie.

**Krok 1 — utwórz plik profilu:**

```bash
cp /opt/pxmox-efemeral-runners/scripts/gha-runners/profile.env.example \
   /etc/pxmox-ephemeral-runners/<nazwa-repo>.env

nano /etc/pxmox-ephemeral-runners/<nazwa-repo>.env
```

**Pola które MUSISZ zmienić** (reszta może zostać jako w przykładzie):

| Pole | Opis | Przykład |
|---|---|---|
| `GITHUB_OWNER` | właściciel repo | `marcus2207-boop` |
| `GITHUB_REPO` | nazwa repo | `nowe-repo` |
| `GITHUB_LABELS` | etykiety runnera | `nowe-repo,pve-ephemeral` |
| `JOB_TARGET_LABEL` | etykieta do matchowania jobów | `nowe-repo` |
| `RUNNER_NAME_PREFIX` | prefiks nazwy LXC (**unikalny**) | `gha-nowe-repo` |
| `STATE_DIR` | katalog stanu (**unikalny**) | `/var/lib/pxmox-ephemeral-runners/nowe-repo` |
| `LOG_DIR` | katalog logów (**unikalny**) | `/var/log/pxmox-ephemeral-runners/nowe-repo` |
| `LOCK_FILE` | plik blokady (**unikalny**) | `${STATE_DIR}/poll.lock` |
| `LAST_POLL_EPOCH_FILE` | plik stanu pollera (**unikalny**) | `${STATE_DIR}/last-poll.epoch` |
| `WATCHER_LOG_FILE` | log watchera (**unikalny**) | `${LOG_DIR}/watchers.log` |
| `GLOBAL_MAX_RUNNERS` | globalny limit — **taki sam we wszystkich profilach** | `2` |

> **Uwaga:** `RUNNER_NAME_PREFIX`, `STATE_DIR`, `LOG_DIR` i `LOCK_FILE` muszą być
> unikalne dla każdego profilu — inaczej profile będą sobie nawzajem kasować runnery.

**Krok 2 — zwaliduj:**

```bash
bash /opt/pxmox-efemeral-runners/scripts/gha-runners/validate-profile.sh \
     --config /etc/pxmox-ephemeral-runners/<nazwa-repo>.env
# oczekiwany output: Profile OK: <owner>/<repo>
```

**Krok 3 — włącz timer:**

```bash
systemctl enable --now pxmox-ephemeral-runners@<nazwa-repo>.timer
```

**Krok 4 — skonfiguruj workflow w repozytorium GitHub:**

```yaml
# .github/workflows/ci.yml
jobs:
  build:
    runs-on: [self-hosted, <JOB_TARGET_LABEL>]
    steps:
      - uses: actions/checkout@v4
      # ...
```

### Usunięcie profilu

```bash
systemctl disable --now pxmox-ephemeral-runners@<nazwa-repo>.timer
rm /etc/pxmox-ephemeral-runners/<nazwa-repo>.env
rm -rf /var/lib/pxmox-ephemeral-runners/<nazwa-repo>
rm -rf /var/log/pxmox-ephemeral-runners/<nazwa-repo>
```

### Zmiana globalnego limitu runnerów

Edytuj `GLOBAL_MAX_RUNNERS` **we wszystkich** plikach profili na hoście:

```bash
# sprawdź aktualną wartość we wszystkich profilach
grep GLOBAL_MAX_RUNNERS /etc/pxmox-ephemeral-runners/*.env

# zmień np. z 2 na 4
sed -i 's/^GLOBAL_MAX_RUNNERS=.*/GLOBAL_MAX_RUNNERS=4/' \
  /etc/pxmox-ephemeral-runners/*.env
```

Zmiana wchodzi w życie od następnego ticku timera — nie wymaga restartu.

---

## Konfiguracja — przegląd wszystkich zmiennych

```bash
# GitHub
GITHUB_OWNER=marcus2207-boop   # właściciel repozytorium
GITHUB_REPO=ai-tenders          # nazwa repozytorium
GITHUB_LABELS=ai-tender,pve-ephemeral  # etykiety instalowane na runnerze
JOB_TARGET_LABEL=ai-tender      # etykieta filtrująca joby w kolejce
RUNNER_EPHEMERAL_LABEL=pve-ephemeral   # etykieta oznaczająca runner jako efemeryczny
GITHUB_RUNNER_GROUP_ID=1        # ID grupy runnerów (1 = domyślna)
GITHUB_API_URL=https://api.github.com
GITHUB_TOKEN_FILE=/root/.config/pxmox-ephemeral-runners/github-token

# Docker
DOCKER_AUTH_CONFIG_FILE=/root/.config/pxmox-ephemeral-runners/docker/config.json
DOCKER_INSECURE_REGISTRIES=<YOUR_REGISTRY_HOST>:5000  # opcjonalne, dla prywatnego registry

# Limity
MAX_RUNNERS=2           # max runnerów z tego jednego profilu
GLOBAL_MAX_RUNNERS=2    # globalny max wszystkich runnerów na hoście (taki sam we wszystkich profilach)
POLL_INTERVAL_SECONDS=60
RUNNER_TIMEOUT_SECONDS=7200       # 2h — po tym czasie runner jest niszczony
RUNNER_OFFLINE_GRACE_SECONDS=300  # gracja na rejestrację w GitHub

# Proxmox
PROXMOX_TEMPLATE_ID=9001
PROXMOX_STORAGE=local-lvm        # lub ram-lxc, zfs, itp.
PROXMOX_BRIDGE=vmbr2
PROXMOX_NAMESERVER=<YOUR_GATEWAY>
PROXMOX_SEARCHDOMAIN=lan
PROXMOX_FULL_CLONE=0              # 0=linked clone (szybszy), 1=full clone
PROXMOX_STATIC_IP_PREFIX=<YOUR_NETWORK_PREFIX>  # puste = DHCP
PROXMOX_STATIC_IP_START=210       # pierwszy host octet dla tego profilu
PROXMOX_STATIC_IP_CIDR=24
PROXMOX_GATEWAY=<YOUR_GATEWAY>
PROXMOX_PIP_CACHE_HOST_PATH=/mnt/pxmox-ephemeral-runners/pip  # puste = bez cache

# Zasoby LXC
RUNNER_CORES=2
RUNNER_MEMORY_MB=8192
RUNNER_DISK_GB=16

# Wersje
ACTIONS_RUNNER_VERSION=2.334.0
PYTHON_TOOLCACHE_VERSION=3.14.6
NODE_TOOLCACHE_VERSION=22.17.0

# Ścieżki stanu — unikalne per profil
RUNNER_NAME_PREFIX=gha-ai-tenders
STATE_DIR=/var/lib/pxmox-ephemeral-runners/ai-tenders
LOG_DIR=/var/log/pxmox-ephemeral-runners/ai-tenders
LOCK_FILE=${STATE_DIR}/poll.lock
LAST_POLL_EPOCH_FILE=${STATE_DIR}/last-poll.epoch
WATCHER_LOG_FILE=${LOG_DIR}/watchers.log
```

---

## Diagnostyka

### Stan timerów

```bash
systemctl list-timers 'pxmox-ephemeral-runners@*'
```

### Logi pollera (na żywo)

```bash
journalctl -u 'pxmox-ephemeral-runners@ai-tenders.service' -f --no-pager
journalctl -u 'pxmox-ephemeral-runners@ai-tenders-user-service.service' -f --no-pager
```

### Aktywne runnery na hoście

```bash
pct list | grep gha-
```

### Globalny licznik runnerów (to samo co liczy kod)

```bash
pct list | awk 'NR>1 && $1>=2000 && $1<=2999 && $2=="running" {count++} END {print count+0}'
```

### Logi watcherów (zakończone runnery)

```bash
tail -f /var/log/pxmox-ephemeral-runners/ai-tenders/watchers.log
tail -f /var/log/pxmox-ephemeral-runners/ai-tenders-user-service/watchers.log
```

### Pliki stanu aktywnych runnerów

```bash
ls -la /var/lib/pxmox-ephemeral-runners/ai-tenders/*.state 2>/dev/null
```

### Audit dryft (czy pliki na hoście == repo)

```bash
cd /opt/pxmox-efemeral-runners
git status --short
sha256sum scripts/gha-runners/*.sh scripts/gha-runners/lib/common.sh
```

### Ręczny cleanup stale runnerów

```bash
CONFIG_FILE=/etc/pxmox-ephemeral-runners/ai-tenders.env \
  bash /opt/pxmox-efemeral-runners/scripts/gha-runners/cleanup-stale-runners.sh
```

### Wymuszone uruchomienie pollera poza harmonogramem

```bash
systemctl start pxmox-ephemeral-runners@ai-tenders.service
```

---

## Typowe problemy

| Problem | Diagnoza | Rozwiązanie |
|---|---|---|
| Runner nie pojawia się w GitHub | `journalctl -u pxmox-ephemeral-runners@<profil>.service` | Sprawdź token, `GITHUB_OWNER`, `GITHUB_REPO` |
| `missing required config: GITHUB_OWNER` | Profil nie wczytany | Sprawdź `EnvironmentFile` w unit file, zwaliduj profil |
| `GitHub token file is not readable` | Brak lub złe uprawnienia tokena | `chmod 0600 /root/.config/pxmox-ephemeral-runners/github-token` |
| `no free VMID in range 2000-2999` | Zbyt wiele LXC | Uruchom `cleanup-stale-runners.sh` |
| `pct clone` fail | Zły `PROXMOX_TEMPLATE_ID` lub storage | `pct status 9001`, `pvesm status` |
| Job nie trafia do runnera | Zły label w `runs-on` | Sprawdź `JOB_TARGET_LABEL` vs `runs-on` w workflow |
| Dwa profile przekraczają limit | `GLOBAL_MAX_RUNNERS` różny w profilach | Ujednolić wartość we wszystkich `.env` |
| IP conflict | `PROXMOX_STATIC_IP_START` zduplikowany | Każdy profil musi mieć inny zakres startowy |

---

## Układ repozytorium

```
scripts/gha-runners/
├── lib/
│   └── common.sh              # wspólna biblioteka: config, GitHub API, zarządzanie LXC
├── systemd/
│   ├── pxmox-ephemeral-runners@.service
│   └── pxmox-ephemeral-runners@.timer
├── profile.env.example        # szablon profilu — kopiuj dla każdego nowego repo
├── poll-and-spawn.sh          # główny poller: sprawdza kolejkę, spawnuje runnery
├── spawn-runner.sh            # klonuje LXC, rejestruje i startuje runner
├── watch-runner.sh            # czeka na zakończenie joba, niszczy LXC
├── cleanup-stale-runners.sh   # usuwa zombie LXC i stale rejestracje GitHub
├── build-template.sh          # buduje bazowy template LXC (jednorazowo)
├── install-runner-template.sh # instaluje runtime wewnątrz template LXC
├── install-host.sh            # instaluje systemd units i katalogi na hoście
└── validate-profile.sh        # waliduje plik profilu przed włączeniem

examples/
├── ai-tenders.env             # gotowy profil dla ai-tenders
└── ai-tenders-user-service.env # gotowy profil dla ai-tenders-user-service

docs/
├── RUNBOOK.md                 # szczegółowy runbook operacyjny
└── AUDIT_2026-07-06.md        # raport z audytu przed ekstrakcją z ai-tenders
```
