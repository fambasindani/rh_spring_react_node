# Déploiement Windows Server — backend GS-RH (NSSM)

Architecture retenue : **aucun conteneur**.

```
Navigateur (https://rh.dgrad.cd)
   │
   ▼
IIS ou Apache (80/443)  ──→  C:\apps\gs-rh\www\rh     (build React)
   │
   └── /api/ , /uploads/  ──→  Service Windows "GS-RH-Backend"
                                    java -jar app.jar  (127.0.0.1:8083)
                                        │
                                        └── JDBC ──→ SQL Server (bdid)
```

| Élément | Valeur |
|---|---|
| Service Windows | `GS-RH-Backend` (NSSM) |
| Répertoire | `C:\apps\gs-rh\backend` |
| Jar | `app.jar` |
| Port | `8083` (écoute sur `127.0.0.1`) |
| Configuration | `config\application-prod.properties` |
| Journaux | `logs\backend.log`, `logs\stdout.log`, `logs\stderr.log` |

> **Installation livrable** : `deploy\windows\package\` contient un
> installateur autonome (console, double-clic) qui réalise les étapes 3 à 6
> ci-dessous sans intervention. La base se configure de deux façons : en
> remplissant `config\application-prod.properties` dans le paquet (aucune
> question), ou en répondant aux questions de la console. Construire le paquet
> avec `deploy\windows\build-package.ps1`, puis copier `dist\GS-RH-Backend\`
> sur le serveur et double-cliquer sur `Installer-GS-RH.cmd`. Les étapes
> manuelles restent documentées pour comprendre et dépanner.

---

## Étape 1 — Construire le jar (poste de développement)

```powershell
cd backend
$env:JAVA_HOME="C:\Program Files\Eclipse Adoptium\jdk-21.0.8.9-hotspot"
.\mvnw.cmd clean package -DskipTests
```

Résultat : `target\microservice-auth-0.0.1-SNAPSHOT.jar` → **renommer en `app.jar`**.

---

## Étape 2 — Installer Java 21 sur le serveur

Installer un **JDK Temurin 21** (même version majeure que le build), puis :

```powershell
java -version          # doit afficher 21.x
where.exe java         # ex. C:\Program Files\Eclipse Adoptium\jdk-21.0.8.9-hotspot\bin\java.exe
```

> Une version 17 provoque `UnsupportedClassVersionError` : le jar est compilé pour Java 21.

---

## Étape 3 — Créer l'arborescence

```powershell
New-Item -ItemType Directory -Force -Path C:\apps\gs-rh\backend\config
New-Item -ItemType Directory -Force -Path C:\apps\gs-rh\backend\logs
New-Item -ItemType Directory -Force -Path C:\apps\gs-rh\backend\uploads\images
Copy-Item .\app.jar C:\apps\gs-rh\backend\
```

Copier ensuite `deploy\windows\application-prod.properties` vers
`C:\apps\gs-rh\backend\config\` puis renseigner les valeurs réelles :

| Propriété | À adapter |
|---|---|
| `spring.datasource.url` | nom/port du serveur SQL, base `bdid` |
| `spring.datasource.username` / `password` | compte SQL dédié (pas `sa`) |
| `jwt.secret` | clé de 64 caractères, **différente de celle du dépôt** |
| `server.address` | `127.0.0.1` si derrière IIS/Apache, sinon `0.0.0.0` |

Générer une clé JWT :

```powershell
-join ((1..32) | ForEach-Object { '{0:x2}' -f (Get-Random -Maximum 256) })
```

---

## Étape 4 — Tester à la main AVANT de créer le service

```powershell
cd C:\apps\gs-rh\backend
& "C:\Program Files\Eclipse Adoptium\jdk-21.0.8.9-hotspot\bin\java.exe" `
    -jar app.jar --spring.profiles.active=prod
```

Attendu dans la console :

```
Tomcat started on port 8083 (http) with context path ''
Started MicroserviceAuthApplication in xx seconds
```

Puis, dans un second terminal :

```powershell
Invoke-WebRequest http://127.0.0.1:8083/api/auth/login -Method POST `
  -ContentType application/json -Body '{"email":"x","password":"y"}'
```

Une réponse **400 ou 401** signifie que l'API et la base répondent. Si vous obtenez
`Connection refused` ou un message JDBC, corrigez maintenant : c'est plus simple à
diagnostiquer ici qu'en service.

Arrêter avec `Ctrl + C`.

> ⚠️ Le test doit être lancé **depuis `C:\apps\gs-rh\backend`** : `ImageController`
> résout `uploads/images` de façon relative. Un mauvais répertoire de travail
> casse l'affichage des photos en production.

---

## Étape 5 — Créer le service

### Option A — script fourni (recommandé)

```powershell
cd deploy\windows
.\install-service.ps1
```

Le script vérifie Java 21, crée les répertoires, installe/actualise le service,
démarre, teste le port et affiche les dernières lignes de log en cas d'échec.
Il **demande lui-même l'élévation** (invite UAC) : inutile d'ouvrir une console
administrateur au préalable.

Options utiles :

```powershell
.\install-service.ps1 -JavaExe "C:\Program Files\Eclipse Adoptium\jdk-21.0.8.9-hotspot\bin\java.exe"
.\install-service.ps1 -OpenFirewall      # si le backend doit être joint directement
```

### Option B — interface NSSM

```powershell
C:\nssm\nssm.exe install GS-RH-Backend
```

> Sur ce poste, NSSM a été installé dans `C:\apps\gs-rh\tools\nssm\nssm.exe`.

| Onglet | Valeur |
|---|---|
| Application → Path | `...\jdk-21...\bin\java.exe` |
| Application → Startup directory | `C:\apps\gs-rh\backend` |
| Application → Arguments | `-Xms256m -Xmx1024m -Dfile.encoding=UTF-8 -Duser.timezone=Africa/Kinshasa -jar app.jar --spring.profiles.active=prod` |
| Details → Startup type | `Automatic` |
| I/O → Output | `C:\apps\gs-rh\backend\logs\stdout.log` |
| I/O → Error | `C:\apps\gs-rh\backend\logs\stderr.log` |
| File rotation | `Rotate files`, 10 Mo |
| Exit actions | `Restart application` |

---

## Étape 6 — Vérifier

```powershell
nssm status GS-RH-Backend      # SERVICE_RUNNING
Get-Content C:\apps\gs-rh\backend\logs\backend.log -Tail 20
Get-NetTCPConnection -LocalPort 8083 -State Listen
```

Test HTTP réel (il n'y a **pas** d'Actuator dans ce projet, `/actuator/health` renverrait 404) :

```powershell
curl.exe -i -X POST http://127.0.0.1:8083/api/auth/login `
  -H "Content-Type: application/json" -d '{\"email\":\"x\",\"password\":\"y\"}'
```

---

## Étape 7 — Exposition réseau

### Scénario A — derrière IIS/Apache (recommandé)

Rien à ouvrir : le backend reste sur `127.0.0.1`. Seuls 80/443 sont publiés.
Configuration du site :

- **IIS** : ARR + URL Rewrite, règles `/api/(.*)` et `/uploads/(.*)` vers `http://127.0.0.1:8083`.
- **Apache** : `ProxyPass /api http://127.0.0.1:8083/api`.

### Scénario B — accès direct (mobile, réseau local)

1. `server.address=0.0.0.0` dans `application-prod.properties`, puis `nssm restart GS-RH-Backend`.
2. Ouvrir le port :

```powershell
New-NetFirewallRule -DisplayName "GS-RH Backend (TCP 8083)" -Direction Inbound `
  -Protocol TCP -LocalPort 8083 -Action Allow -Profile Domain,Private
```

N'ouvrir 8083 vers Internet que si l'app mobile Flutter doit joindre l'API sans
reverse proxy — dans ce cas, prévoir un accès HTTPS (VPN ou reverse proxy).

---

## Étape 8 — Déployer le frontend

Sur le poste de développement :

```powershell
cd rh-app
$env:VITE_BACKEND_URL="same-origin"
npm run build
```

Copier **le contenu** de `dist\` vers `C:\apps\gs-rh\www\rh\` (l'application est
compilée avec la base `/rh/`), puis configurer le site IIS/Apache.

---

## Mise à jour de l'application

```powershell
nssm stop GS-RH-Backend
Copy-Item C:\apps\gs-rh\backend\app.jar C:\apps\gs-rh\backend\app.jar.bak -Force
Copy-Item \\poste\partage\app.jar C:\apps\gs-rh\backend\app.jar -Force
nssm start GS-RH-Backend
Get-Content C:\apps\gs-rh\backend\logs\backend.log -Tail 20
```

Retour arrière si la nouvelle version échoue :

```powershell
nssm stop GS-RH-Backend
Copy-Item C:\apps\gs-rh\backend\app.jar.bak C:\apps\gs-rh\backend\app.jar -Force
nssm start GS-RH-Backend
```

---

## Commandes utiles

| Action | Commande |
|---|---|
| Démarrer | `nssm start GS-RH-Backend` |
| Arrêter | `nssm stop GS-RH-Backend` |
| Redémarrer | `nssm restart GS-RH-Backend` |
| Statut | `nssm status GS-RH-Backend` |
| Modifier | `nssm edit GS-RH-Backend` |
| Supprimer | `nssm remove GS-RH-Backend confirm` |
| Logs applicatifs | `Get-Content logs\backend.log -Wait -Tail 50` |
| Erreurs de démarrage | `Get-Content logs\stderr.log -Tail 50` |

---

## Dépannage

| Symptôme | Cause probable |
|---|---|
| Service `PAUSED` / s'arrête aussitôt | `stderr.log` : mauvais chemin java, port occupé, erreur JDBC. |
| `UnsupportedClassVersionError` | JDK différent de 21 sur le serveur. |
| `Port 8083 was already in use` | `Get-NetTCPConnection -LocalPort 8083` puis arrêter le processus. |
| `Connection refused` sur `/api` | Service arrêté, ou `server.address=127.0.0.1` alors que l'appel vient d'une autre machine. |
| 401/403 sur tous les appels | `jwt.secret` modifié → les anciens jetons sont invalides, se reconnecter. |
| Photos en 404 | Répertoire de travail incorrect (doit être `C:\apps\gs-rh\backend`) ou `uploads\images` vide. |
| Accents illisibles dans les logs | `-Dfile.encoding=UTF-8` absent des arguments. |
| Dates décalées d'une heure | `-Duser.timezone=Africa/Kinshasa` absent. |
| Téléversement > 15 Mo refusé | `maxAllowedContentLength` (IIS) ou `LimitRequestBody` (Apache) **et** `spring.servlet.multipart.*`. |

---

## Sauvegarde

- **Base** : `BACKUP DATABASE bdid TO DISK='D:\backup\bdid.bak'` (planifiée quotidiennement).
- **Photos** : `C:\apps\gs-rh\backend\uploads\` (sauvegarde quotidienne, c'est la seule donnée non reproductible).
- **Configuration** : `C:\apps\gs-rh\backend\config\` (contient le mot de passe SQL → coffre ou ACL restrictive).

## Sécurité — avant mise en production

- [ ] Compte SQL dédié (`gsrh_app`) au lieu de `sa`, droits limités à `bdid`.
- [ ] `jwt.secret` régénéré (celui du dépôt est public sur GitHub).
- [ ] `config\` en lecture seule pour le compte du service, inaccessible aux utilisateurs standard.
- [ ] Port 1433 non exposé sur Internet ; 8083 non exposé si reverse proxy.
- [ ] HTTPS actif sur le site (IIS/Apache), HTTP redirigé.
- [ ] Sauvegardes restaurées au moins une fois pour vérification.
