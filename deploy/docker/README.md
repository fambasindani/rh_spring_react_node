# Déploiement Docker — GS-RH

Pile de production :

```
Navigateur
   │  https://rh.dgrad.cd
   ▼
┌───────────────────────────── conteneur frontend (nginx) ─────────────────────────────┐
│  /rh/       → build React (fichiers statiques)                                        │
│  /api/      → proxy ─────────────┐                                                    │
│  /uploads/  → proxy ─────────────┤                                                    │
└──────────────────────────────────┼────────────────────────────────────────────────────┘
                                   ▼
                    conteneur backend (Spring Boot :8083)
                                   │  JDBC
                                   ▼
                    SQL Server (hors Docker : hôte Windows ou serveur dédié)
```

Deux conteneurs seulement. Le scanner NAPS2 et l'application mobile Flutter ne sont
**pas** conteneurisés : ils doivent rester sur le poste de l'agent (accès USB / caméra / GPS).

---

## 1. Choix de la plateforme Docker sur Windows Server

| Option | Verdict |
|---|---|
| **Docker Engine dans une VM Linux (Hyper-V)** | **Recommandé.** Supporté, léger, images `eclipse-temurin` / `nginx` standards. |
| Docker Engine natif Windows Server | Uniquement des conteneurs **Windows** : images de 5 Go, pas d'image nginx officielle. À éviter. |
| Docker Desktop | Licence et support **exclus** de Windows Server (postes de dev uniquement). |

La suite suppose l'option 1 : une VM Ubuntu 22.04/24.04 sur Hyper-V, réseau en mode
« External » (la VM obtient une IP du réseau, ou l'on publie 80/443 via NAT).

### 1.1 Créer la VM

```powershell
# Sur le serveur Windows (PowerShell administrateur)
Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All
# Puis, dans le Gestionnaire Hyper-V :
#  - Commutateur virtuel externe "Externe"
#  - VM Ubuntu Server 24.04, 4 vCPU, 4 Go RAM, 60 Go disque
```

### 1.2 Installer Docker Engine dans la VM

```bash
sudo apt update && sudo apt upgrade -y
sudo apt install -y ca-certificates curl gnupg
sudo install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
  | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
sudo chmod a+r /etc/apt/keyrings/docker.gpg

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo $VERSION_CODENAME) stable" \
  | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

sudo apt update
sudo apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo usermod -aG docker $USER   # puis se reconnecter
docker run --rm hello-world
```

---

## 2. Récupérer le projet et configurer

```bash
sudo mkdir -p /opt/gs-rh && sudo chown $USER:$USER /opt/gs-rh
git clone https://github.com/fambasindani/rh_spring_react_node.git /opt/gs-rh
cd /opt/gs-rh

cp deploy/docker/env.example .env
nano .env          # renseigner DB_*, JWT_SECRET, HTTP_PORT
chmod 600 .env
```

Points importants dans `.env` :

- `DB_URL` : si SQL Server est sur l'hôte Windows, utiliser `host.docker.internal`
  (déjà déclaré dans `docker-compose.yml`) ou l'IP LAN du serveur SQL.
- `JWT_SECRET` : **obligatoirement** différent de celui du dépôt (`openssl rand -hex 32`).
- `PUBLIC_ORIGIN=same-origin` : l'image n'embarque aucune URL de domaine, elle peut donc
  être réutilisée telle quelle en recette et en production.

---

## 3. Construire et démarrer

```bash
docker compose build          # ~3-6 min la première fois
docker compose up -d
docker compose ps
docker compose logs -f backend
```

Attendu : `gs-rh-backend` en `healthy`, `gs-rh-frontend` démarré.

Tester :

```bash
curl -i http://localhost:8080/health              # ok
curl -i http://localhost:8080/rh/                 # 200 (page de connexion)
curl -i -X POST http://localhost:8080/api/auth/login \
     -H "Content-Type: application/json" \
     -d '{"email":"x","password":"y"}'            # 401/400 JSON = proxy OK
```

---

## 4. HTTPS

1. Obtenir les certificats (autorité de certification de la DGRAD, ou Let's Encrypt)
   puis les placer dans `/opt/gs-rh/certs/fullchain.pem` et `privkey.pem`.
2. Démarrer avec la surcouche TLS :

```bash
docker compose -f docker-compose.yml -f docker-compose.tls.yml up -d
```

3. Adapter `server_name` dans `deploy/docker/nginx-tls.conf`.

> Alternative : conserver Apache sur Windows en frontal et se limiter à publier
> `HTTP_PORT=8080` en `127.0.0.1`. Apache proxifie alors vers la VM Docker.

---

## 5. Exploitation

### Mise à jour

```bash
cd /opt/gs-rh
git pull
docker compose build
docker compose up -d          # redémarrage à chaud, volume uploads conservé
docker compose ps
```

Le volume `gs-rh-uploads` n'est jamais supprimé par `up -d` ni par `down`.
**Ne jamais lancer `docker compose down -v`** : cela effacerait les photos des agents.

### Sauvegarde

```bash
# Photos / pièces jointes
docker run --rm -v gs-rh-uploads:/data -v /opt/backup:/backup alpine \
  tar czf /backup/uploads-$(date +%F).tar.gz -C /data .

# Base de données (depuis un poste disposant de sqlcmd)
sqlcmd -S SRV-SQL -d bdid -U sa -C -Q "BACKUP DATABASE bdid TO DISK='D:\backup\bdid.bak'"
```

### Journaux

```bash
docker compose logs -f --tail=200 backend
docker compose logs -f frontend
```

### Redémarrage / arrêt

```bash
docker compose restart backend
docker compose down
```

---

## 6. Dépannage

| Symptôme | Cause / solution |
|---|---|
| `backend` reste `unhealthy` | Lire `docker compose logs backend` : erreur JDBC ou port occupé. |
| `502 Bad Gateway` sur `/api/` | Backend arrêté ou en échec de démarrage (voir logs). |
| Erreur JDBC au démarrage | `DB_URL` : `host.docker.internal` non résolu → utiliser l'IP LAN ; pare-feu SQL Server ; `trustServerCertificate=true`. |
| Photos en 404 | Volume `gs-rh-uploads` non monté, ou `FILE_UPLOAD_DIR` différent de `/app/uploads`. |
| Téléversement refusé (> 15 Mo) | `client_max_body_size` (nginx) **et** `SPRING_SERVLET_MULTIPART_*`. |
| Dates décalées | Vérifier `TZ` (conteneur et SQL Server). |
| `no space left on device` | `docker system prune -af --volumes` (⚠️ après sauvegarde) et rotation des logs déjà configurée. |
| Port 80/443 déjà pris | Apache tourne encore sur la VM : `systemctl stop apache2` ou choisir `HTTP_PORT=8080`. |

---

## 7. Sécurité — avant mise en production

- [ ] `JWT_SECRET` régénéré (celui du dépôt est public sur GitHub).
- [ ] Mot de passe `sa` remplacé par un compte SQL dédié (`gsrh_app`, droits limités à `bdid`).
- [ ] `.env` en `chmod 600`, jamais committé.
- [ ] Port 1433 **non** exposé sur Internet ; 8083 jamais publié (déjà le cas : `expose` seulement).
- [ ] HTTPS actif + HSTS.
- [ ] Sauvegardes testées (restauration réelle une fois par trimestre).
- [ ] `DDL_AUTO=validate` une fois le schéma figé.

---

## 8. Fichiers fournis

| Fichier | Rôle |
|---|---|
| `docker-compose.yml` | Définition des services backend + frontend |
| `docker-compose.tls.yml` | Surcouche HTTPS (ports 80/443, certificats) |
| `deploy/docker/Dockerfile.backend` | Build Maven + image JRE 21 non-root |
| `deploy/docker/Dockerfile.frontend` | Build Vite + nginx |
| `deploy/docker/nginx.conf` | SPA `/rh/`, proxy `/api/` et `/uploads/` |
| `deploy/docker/nginx-tls.conf` | Variante HTTPS |
| `deploy/docker/env.example` | Modèle de `.env` |
| `.dockerignore` | Exclut `node_modules`, `target`, `.env`, mobile, scans |
