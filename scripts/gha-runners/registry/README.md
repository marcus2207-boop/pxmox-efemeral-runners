# Proxmox Local Registry

Dedykowany rejestr obrazów Docker do wykorzystania w sieci Proxmox, ze szczególnym uwzględnieniem GitHub Actions Runnerów.
Zgodnie z podjętą decyzją architektoniczną, rejestr uruchamiany jest **natywnie wewnątrz kontenera LXC** jako usługa systemd, bez użycia warstwy Dockera (aby uniknąć zagnieżdżania wirtualizacji).

## Wymagania wstępne (Dedykowany LXC)

- **System**: Debian 12 (bookworm)
- Brak wymogów dotyczących włączenia unprivileged nesting czy instalacji samego demona Dockera.

## Instalacja natywna (z pakietów Debiana)

1. Połącz się do nowo utworzonego kontenera LXC z Debian 12 (bookworm).
2. Wykonaj aktualizację list i zainstaluj dedykowaną paczkę `docker-registry` oraz aplikację z narzędziem `htpasswd`:

```bash
sudo apt-get update
sudo apt-get install -y docker-registry apache2-utils
```

3. Edytuj lub nadpisz plik `/etc/docker/registry/config.yml`, aby miał następującą strukturę (aktywacja uwierzytelniania `htpasswd`):

```yaml
version: 0.1
log:
  fields:
    service: registry
storage:
  cache:
    blobdescriptor: inmemory
  filesystem:
    rootdirectory: /var/lib/docker-registry
http:
  addr: :5000
  headers:
    X-Content-Type-Options: [nosniff]
auth:
  htpasswd:
    realm: basic-realm
    path: /etc/docker/registry/htpasswd
```

4. Utwórz plik hasła dla Twojego użytkownika (zamień `myuser` na swoją nazwę, zostaniesz zapytany o hasło):

```bash
sudo htpasswd -Bc /etc/docker/registry/htpasswd myuser
```

5. Zrestartuj usługę, aby zastosować nową konfigurację i włącz ją przy autostarcie:

```bash
sudo systemctl enable --now docker-registry
sudo systemctl restart docker-registry
sudo systemctl status docker-registry
```

## Konfiguracja TLS / HTTPS

Zadeklarowałeś, że certyfikaty HTTPS zostaną skonfigurowane samodzielnie. Najpopularniejsze podejścia to postawienie **Nginx / Traefik / Caddy** na tym samym LXC przed demonem `docker-registry` pełniącym rolę Reverse Proxy (np. wystawiającym standardowy port 443 i proxy-ującym na `localhost:5000`).

## GitHub Actions

Gdy rejestr zacznie działać pod certyfikatem TLS, do wypychania z runnerów użyjesz przygotowanego workflow `.github/workflows/build-proxmox-registry.yml`.

Upewnij się, że w konfiguracji repozytorium na GitHub (Settings -> Secrets and variables -> Actions) masz ustawione poniższe sekrety:
- `PROXMOX_REGISTRY_HOST` - np. `registry.mojadomena.local`
- `PROXMOX_REGISTRY_USER` - użytkownik, którego użyłeś poleceniem `htpasswd`
- `PROXMOX_REGISTRY_PASSWORD` - hasło, które wpisałeś w kroku instalacji
