## Installation & Setup

### Voraussetzungen

| Tool | Zweck | Installieren |
|------|-------|-------------|
| [`yq`](https://github.com/mikefarah/yq) (mikefarah, v4) | YAML lesen/schreiben | `pip install yq` oder Release-Binary |
| `python3` + `PyYAML` | ssh_config rendern | `pip install pyyaml` |
| `ssh-keygen`, `ssh-keyscan` | Keys & Certs erzeugen | Teil von OpenSSH |

### Erstes Setup

```bash
git clone <dieses-repo> ssh-fleet
cd ssh-fleet

# Erzeugt User-CA + Host-CA (falls nicht vorhanden), generiert den Fleet-Key,
# signiert ihn, und hängt Include in ~/.ssh/config ein.
scripts/setup_ssh.sh
```

> **Wichtig:** Die CA-Privatkeys (`ca/ca_user_key`, `ca/ca_host_key`) sind per
> `.gitignore` ausgeschlossen. Vor einem Commit mit SOPS/age verschlüsseln:
> `sops -e ca/ca_user_key > ca/ca_user_key.enc`

### Host registrieren

**Interaktiv** (Prompts für alle Felder):
```bash
scripts/add_host.sh
```

**Mit Parametern:**
```bash
scripts/add_host.sh --name web01 --address 10.0.1.10 --user deploy --port 22 --group webservers
```

**Mit Bootstrap** – verbindet sich einmalig per Passwort oder Bootstrap-Key,
signiert den Host-Key mit der Host-CA und konfiguriert `sshd` automatisch
(`TrustedUserCAKeys`, `HostCertificate`):
```bash
scripts/add_host.sh \
  --name web01 \
  --address 10.0.1.10 \
  --bootstrap \
  --bootstrap-key ~/.ssh/id_ed25519_admin
```

Der Bootstrap-User braucht `sudo` auf dem Zielhost.

### Nach jedem neuen Host

```bash
# Aktualisiert known_hosts-Pattern, ssh_config und User-Zertifikat.
scripts/setup_ssh.sh

# Verbindung testen – kein TOFU-Prompt, Cert-Auth:
ssh web01
```

### Zertifikat erneuern

Zertifikate laufen nach 52 Wochen ab. Einfach `setup_ssh.sh` erneut ausführen:
```bash
scripts/setup_ssh.sh   # signiert den Fleet-Key frisch
ssh-keygen -Lf ~/.ssh/id_ed25519_fleet-cert.pub   # Ablaufdatum prüfen
```

---

## Repo-Konzept: `ssh-fleet-access`

**Grundidee:** Eine YAML-Inventory-Datei ist die Single Source of Truth. Beide Scripts lesen/schreiben nur diese Datei – keine Duplikation von Host-Infos.

```
ssh-fleet-access/
├── inventory/
│   └── hosts.yaml          # SoT: alle Hosts, Gruppen, User, Ports
├── scripts/
│   ├── add_host.sh         # neuen Host registrieren
│   ├── setup_ssh.sh        # lokale config + key + distribution
│   └── lib/common.sh       # gemeinsame Funktionen (Logging, yaml-parsing)
├── templates/
│   └── ssh_config.tmpl     # Jinja2/Python-Template für Host-Blöcke
└── README.md
```

### `inventory/hosts.yaml`
```yaml
hosts:
  - name: web01
    address: 10.0.1.10
    user: deploy
    port: 22
    group: webservers
  - name: db01
    address: 10.0.1.20
    user: deploy
    port: 2222
    group: databases
```

### `add_host.sh` (Bash)
- Nimmt Parameter (`--name --address --user --port --group`) oder interaktiv per `read`
- Validiert: Name eindeutig? IP/Hostname per `getent`/`ping` erreichbar?
- Hängt Eintrag per `yq` (mikefarah/yq, geht auch ohne Python-Dependency) an `hosts.yaml`
- Optional: Connectivity-Test mit vorhandenem Bootstrap-Zugang (Passwort oder Admin-Key)
- Commit/PR-Hinweis am Ende, da Inventory versioniert werden soll (Git als Audit-Trail)

### `setup_ssh.sh` (Bash, ruft ggf. Python-Helper)
1. Prüft, ob `~/.ssh/id_ed25519_fleet` existiert, sonst `ssh-keygen -t ed25519 -f ... -C "$(whoami)@fleet"`
2. Generiert aus `hosts.yaml` einen `ssh_config`-Block (hier lohnt sich **Python statt Bash** – YAML-Parsing + Templating ist in Bash schmerzhaft):
   ```python
   # scripts/render_ssh_config.py
   import yaml, sys
   from pathlib import Path

   inv = yaml.safe_load(Path("inventory/hosts.yaml").read_text())
   lines = []
   for h in inv["hosts"]:
       lines.append(f"Host {h['name']}")
       lines.append(f"    HostName {h['address']}")
       lines.append(f"    User {h['user']}")
       lines.append(f"    Port {h.get('port', 22)}")
       lines.append(f"    IdentityFile ~/.ssh/id_ed25519_fleet\n")
   Path("build/fleet_ssh_config").write_text("\n".join(lines))
   ```
3. Fügt in `~/.ssh/config` einmalig `Include ~/.ssh/fleet_ssh_config` ein (idempotent prüfen, nicht doppelt einfügen)
4. Kopiert `build/fleet_ssh_config` nach `~/.ssh/fleet_ssh_config`
5. Verteilt Public Key: Schleife über Hosts mit `ssh-copy-id -i ~/.ssh/id_ed25519_fleet.pub -p $port $user@$address` — braucht einen initialen Zugang (Passwort oder Bootstrap-Key), das kann das Script nicht umgehen

### Designentscheidungen, die du gegenchecken solltest

- **Statische Infra + wenig Hosts** → Einzel-Key-Distribution ist ok. Wächst das Team/die Fleet, lohnt sich eine **SSH-CA** (`ssh-keygen -s`) statt Pubkey-Verteilung – dann muss bei Personalwechsel nichts auf den Hosts angefasst werden, nur Zertifikate laufen ab.
- **Idempotenz:** beide Scripts sollten mehrfach ausführbar sein ohne Duplikate (Include-Zeile, Host-Blöcke, YAML-Einträge).
- **`yq` vs. Python:** Für reines Anhängen eines Eintrags reicht `yq`. Sobald Templating/Logik dazukommt (Gruppen, bedingte Blöcke), ist Python wartbarer.

Soll ich dir die zwei Scripts (`add_host.sh`, `setup_ssh.sh`) komplett ausprogrammieren?


## SSH Certificate Authority – Funktionsweise

Statt jeden Public Key einzeln auf jedem Host zu hinterlegen (`authorized_keys`), signiert eine zentrale CA die User-Keys. Die Hosts vertrauen nicht dem Key selbst, sondern der **Unterschrift der CA**. Neuer User → CA signiert seinen Key → fertig, kein Rollout auf Hosts nötig.

### 1. CA erzeugen (einmalig, sicher aufbewahren)

```bash
ssh-keygen -t ed25519 -f ca_user_key -C "fleet-ca"
# ca_user_key (privat, NIEMALS verteilen) + ca_user_key.pub
```

### 2. Hosts der CA vertrauen lassen

Auf jedem Server in `/etc/ssh/sshd_config`:
```
TrustedUserCAKeys /etc/ssh/ca_user_key.pub
```
`ca_user_key.pub` wird einmalig verteilt (z.B. über dein bestehendes `add_host.sh`, oder Ansible/Config-Management). `sshd` neu laden.

### 3. User-Key signieren

User generiert seinen eigenen Keypair wie gewohnt:
```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519
```

Du (oder ein Script) signierst den **Public Key** des Users mit der CA:
```bash
ssh-keygen -s ca_user_key -I "alexander@fleet" \
  -n deploy,root \
  -V +52w \
  ~/.ssh/id_ed25519.pub
```

Erzeugt `id_ed25519-cert.pub`. Wichtige Flags:
- `-I` – Identity/Label, taucht in Server-Logs auf (Audit!)
- `-n` – Principals, d.h. für welche Linux-User dieses Zertifikat gilt (muss zum `User` im ssh_config matchen)
- `-V` – Gültigkeitsfenster, z.B. `+52w` oder `-V "2026-07-01:2026-12-31"`

### 4. Client nutzt Zertifikat statt/zusätzlich zum Key

```
# ~/.ssh/config
Host web01
    HostName 10.0.1.10
    User deploy
    IdentityFile ~/.ssh/id_ed25519
    CertificateFile ~/.ssh/id_ed25519-cert.pub
```

`ssh-keygen -Lf id_ed25519-cert.pub` zeigt Inhalt/Ablaufdatum eines Zertifikats an – nützlich fürs Debugging.

### Warum das für dein Repo-Konzept relevant ist

- **Onboarding:** `add_host.sh` verteilt einmalig `ca_user_key.pub`, danach nie wieder pro-User-Rollout
- **Offboarding:** Kein Entfernen aus `authorized_keys` auf jedem Host nötig – Zertifikat läuft einfach ab (`-V`). Für sofortigen Entzug brauchst du zusätzlich eine `RevokedKeys`-Datei (`sshd_config: RevokedKeys /etc/ssh/revoked_keys`) und `ssh-keygen -k` zum Pflegen der KRL
- **Audit:** `-I` Label landet in `/var/log/auth.log`, du siehst genau welches Zertifikat sich wann eingeloggt hat

### Host-Keys ebenfalls per CA (optional, aber sauberer)

Analog kannst du auch **Server-Host-Keys** signieren, damit User nicht bei jedem neuen Host "Host key verification failed" bestätigen müssen – das würde dein `setup_ssh.sh` erheblich vereinfachen, weil kein manuelles Trust-on-first-use mehr nötig ist. Sag Bescheid, wenn du das auch durchgehen willst, oder ob ich dir jetzt `setup_ssh.sh`/`add_host.sh` mit CA-Integration in Python+Bash bauen soll.


## Lösung: Host-Keys per CA signieren (löst TOFU)

Analog zu User-Zertifikaten signiert die CA auch die **Host-Keys** der Server. Der Client vertraut dann der CA statt jedem einzelnen Host-Key manuell zu bestätigen.

### 1. Separate Host-CA erzeugen

Nicht dieselbe CA wie für User-Keys verwenden – sauber trennen:
```bash
ssh-keygen -t ed25519 -f ca_host_key -C "fleet-host-ca"
```

### 2. Host-Key jedes Servers signieren

Jeder Server hat bereits einen Host-Key (`/etc/ssh/ssh_host_ed25519_key.pub`). Den signierst du zentral:

```bash
ssh-keygen -s ca_host_key -I "web01.fleet" \
  -h \
  -n web01,10.0.1.10 \
  -V +52w \
  ssh_host_ed25519_key.pub
```

Wichtig: `-h` markiert es als **Host**-Zertifikat (nicht User). `-n` listet die Namen/IPs, unter denen der Host erreichbar ist – muss zur Verbindungsadresse passen, sonst Mismatch-Fehler.

Ergebnis: `ssh_host_ed25519_key-cert.pub`. Auf dem Server in `sshd_config` eintragen:
```
HostKey /etc/ssh/ssh_host_ed25519_key
HostCertificate /etc/ssh/ssh_host_ed25519_key-cert.pub
```
`sshd` neu laden.

### 3. Client: CA statt Host-Key vertrauen

Statt `known_hosts` pro Host zu pflegen, eine Zeile in `~/.ssh/known_hosts`:
```
@cert-authority *.fleet,10.0.1.* ssh-ed25519 AAAAC3Nza... (Inhalt von ca_host_key.pub)
```

Das `@cert-authority`-Pattern sagt: "jedem Host, dessen Zertifikat von diesem CA-Key signiert ist und dessen Name auf `*.fleet` oder `10.0.1.*` matcht, vertraue ich automatisch." Kein TOFU-Prompt mehr, kein manuelles `yes` bei neuen Hosts.

### Integration in dein Workflow

```
add_host.sh:
  1. Host zu hosts.yaml hinzufügen
  2. Per initialem Zugang (Bootstrap-Key/Passwort) auf Host verbinden
  3. Host-Public-Key abholen: ssh-keyscan -t ed25519 <ip>
  4. Mit ca_host_key signieren (-h -n <name>,<ip> -V +52w)
  5. Signiertes Zertifikat zurück auf Host kopieren
  6. sshd_config Zeilen (HostKey/HostCertificate) setzen, sshd reload

setup_ssh.sh:
  1. Prüft ob @cert-authority-Zeile in known_hosts existiert, sonst einfügen
  2. User-Key generieren + signieren (wie vorher besprochen)
  3. ssh_config Block rendern
```

### Praktischer Nebeneffekt

Damit ist Schritt 5 aus `add_host.sh` (Public-Key-Verteilung) komplett automatisierbar, da du sowieso schon per Bootstrap-Zugang auf den Host musst, um seinen Host-Key zu signieren – im selben Rutsch kannst du dort auch `sshd_config` patchen und `TrustedUserCAKeys` für die User-CA setzen.

Zwei CAs (User + Host), zwei private Keys, die sicher aufbewahrt werden müssen (z.B. als GPG-verschlüsselte Datei im Repo, oder besser: Vault/SOPS, da du das ja aus deiner Victron/ScyllaDB-Infra schon kennst mit SOPS/age).

Soll ich dir `add_host.sh` mit CA-Signing-Logik als vollständiges Script schreiben?
