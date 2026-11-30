# Sections du rapport — perso3F

> **État des preuves au 30 novembre 2026 :** les tests applicatifs passent
> localement avec Node.js 22.15.1 (6/6). Le client Docker 29.9.3 est installé,
> mais le moteur Linux n'est pas joignable (`dockerDesktopLinuxEngine` absent).
> Jenkins et son validateur Groovy ne sont pas disponibles ici. Les constructions
> d'images, mesures Docker et exécutions Jenkins restent donc à effectuer sur
> l'agent Linux de l'équipe; aucune valeur ni exécution n'est inventée.

## 5. Dockerfile et performance de build

### 5.1 Construction de l'image

Le service TaskBoard est une API HTTP Node.js utilisant les modules intégrés à
Node et ne déclare aucune dépendance externe dans `app/package.json`. Le
Dockerfile [app/Dockerfile](../app/Dockerfile) conserve une construction en deux
étapes. L'étape `build` copie le manifeste, le serveur et les tests, puis exécute
`npm test`. Une erreur de test interrompt ainsi la construction de l'image. Le
`npm install` a été supprimé : en l'absence de dépendances, il n'apportait aucun
fichier nécessaire à l'application et ajoutait une étape réseau inutile.

L'étape `runtime` repart de l'image officielle `node:<version>-alpine` et ne
copie que `package.json` et `server.js`. Les tests et les fichiers de
développement restent hors de l'image finale. Le paramètre de construction
`NODE_VERSION` permet d'utiliser la même recette avec les versions 18, 20 et 22;
sa valeur par défaut reste 20 pour préserver le comportement existant. Jenkins
transmet la version à chaque build. `APP_VERSION` inscrit la version publiée
dans le label OCI `org.opencontainers.image.version`. Le conteneur utilise
l'utilisateur non privilégié `node`, expose le port 3000 et vérifie
périodiquement la route `/health`.

Le fichier [app/.dockerignore](../app/.dockerignore) écarte les caches npm,
journaux, couverture de tests, artefacts d'anciennes exécutions, fichiers
d'environnement et fichiers Git. Les sources et le répertoire `test` sont
conservés, car le Dockerfile les copie et s'appuie sur les tests durant le
build. Cette liste évite notamment d'envoyer d'anciens `.tar.gz` et fichiers
locaux au démon Docker.

### 5.2 Comparaison des versions et mesures

Le projet déclare `node >=18`. Les six tests unitaires ont été exécutés
localement avec Node.js 22.15.1 : **6 réussis, 0 échec**. Ce résultat valide
l'application sur cette version locale, mais ne constitue pas un résultat de
build Docker. Le pipeline sélectionne Node.js 18, 20 et 22 via `NODE_VERSION`;
les trois builds doivent réussir sur l'agent avant de conclure à leur
compatibilité.

| Runtime | Build Docker | Taille de l'image | Conclusion |
|---|---|---:|---|
| Node.js 18 Alpine | Non exécuté ici | Non mesurée | À relever dans `artifacts/image-sizes.csv` |
| Node.js 20 Alpine | Non exécuté ici | Non mesurée | À relever dans `artifacts/image-sizes.csv` |
| Node.js 22 Alpine | Non exécuté ici | Non mesurée | Tests locaux Node 22.15.1 passés; build Docker à confirmer |

Le pipeline consigne pour chaque image son nombre d'octets dans
`artifacts/image-sizes.csv`. La taille affichée par `docker image inspect`
correspond à la taille cumulée non compressée de l'image locale; elle ne doit
pas être confondue avec le poids des archives gzip livrées. Le choix définitif
entre les trois runtimes doit s'appuyer sur ces builds et mesures réelles, ainsi
que sur la politique de maintenance Node retenue par l'équipe.

### 5.3 Cache Docker et contexte

Le build sépare les instructions stables des changements de code : le manifeste
et le serveur sont copiés avant les tests. Docker peut réutiliser les couches
tant que leur instruction et leurs fichiers d'entrée n'ont pas changé. Une
modification des tests invalide la couche `RUN npm test`, tandis qu'une
modification de fichiers hors du contexte Docker n'invalide aucune couche.
Jenkins demande `--progress=plain` et conserve la sortie de chaque build dans
`artifacts/logs/`.

Le stage **Mesure du cache Docker** exécute deux builds Node 22 identiques sur
le même agent : le premier avec `--no-cache`, le second avec le cache conservé.
Il consigne les durées en millisecondes, la présence de couches `CACHED` et
l'indicateur `warm_faster` dans `artifacts/docker-cache-times.csv`. L'absence
de couche `CACHED` fait échouer ce stage; la durée seule ne suffit donc pas à
prétendre que le cache a été utilisé.

Le stage **Mesure du .dockerignore** crée deux contextes temporaires identiques
avec un fichier de test aléatoire de 8 Mio sous `artifacts/` : l'un conserve
`.dockerignore`, l'autre le retire. Les builds sans cache journalisent la durée
en millisecondes et la ligne de transfert du contexte dans
`artifacts/docker-context-times.csv`; les fichiers temporaires sont supprimés
en fin de stage. Cette mesure contrôlée démontre l'effet de la règle
`artifacts`, sans prétendre qu'un tel fichier existait dans le contexte normal
du dépôt.

| Essai | Cache | Durée observée | Observation |
|---|---|---:|---|
| 1 | Désactivé (`--no-cache`) | Non mesurée ici | Valeur `cold_ms` produite dans `docker-cache-times.csv` |
| 2 | Activé, build identique | Non mesurée ici | `warm_ms`, `warm_faster` et au moins une couche `CACHED` |

Le contexte a été examiné avant modification : il contient le manifeste,
serveur, tests, Dockerfile et fichier d'exclusion, sans `node_modules` ni
artefacts présents. Les motifs ajoutés ciblent caches, logs, couverture, fichiers
d'environnement et livrables d'anciennes exécutions. Le moteur Docker étant
injoignable localement, les builds Node 18/20/22, les tailles, les durées et les
transferts de contexte n'ont pas pu être mesurés. Ces résultats resteront
explicitement à renseigner depuis les CSV et journaux Jenkins.

Le tableau comparatif du contexte sera produit par le même stage automatisé :

| Contexte | Durée | Transfert Docker |
|---|---:|---:|
| Avec `.dockerignore` | Non mesurée ici | À relever dans `docker-context-times.csv` |
| Sans `.dockerignore` | Non mesurée ici | À relever dans `docker-context-times.csv` |

## 8. Pipeline 3 — Build versionné et artefacts

### 8.1 Déclenchement et validation de version

Le job Multibranch Pipeline `taskboard-tag` doit activer **Discover tags** et
utiliser `Jenkinsfile.tag` comme *Script Path*. Le pipeline n'exécute son stage
principal que pour les tags correspondant à `vX.Y.Z`; un tag mal formé tel que
`v1.0` est ignoré. Le paramètre `DOCKER_AGENT_LABEL` vaut `docker` par défaut :
un worker **Linux** portant ce label doit être configuré avec accès au démon
Docker, Node.js, Bash, `sed`, `curl`, `gzip`, `sha256sum` et les utilitaires
GNU/Linux courants (`awk`, `cp`, `dd`, `grep`, `mktemp`, `sort`, `tee`, `tr`).

Après le checkout, le stage **Validation de version** lit la version avec
`node -p "require('./app/package.json').version"`, retire le préfixe `v` et
compare les deux valeurs. Une divergence interrompt le build avec les deux
versions affichées; le stage Docker vient seulement après cette validation.
Ainsi, `v1.0.0` avec le manifeste `1.0.0` passe ce contrôle, tandis que
`v1.0.1` avec le manifeste `1.0.0` échoue avant tout build Docker.

Pour le tag `v1.0.0`, le dépôt contient une version `1.0.0` dans le manifeste du
commit tagué; `v1.0.1` désigne également, dans l'historique local examiné, un
manifeste `1.0.0`, tandis que le tag court `v1.0` ne correspond pas au motif
attendu. La branche de travail actuelle porte une version différente; c'est
pourquoi les validations doivent être exécutées sur le commit du tag et non sur
la branche courante. Ces vérifications du dépôt ne prouvent pas qu'un build
Jenkins a été exécuté.

### 8.2 Construction, tests et images

Pour chaque runtime Node.js 18, 20 et 22, le pipeline construit l'image avec la
version validée, puis démarre un conteneur sur un port hôte disponible. Le
serveur expose `/health` et écoute sur `0.0.0.0:3000`; un stage de readiness
interroge cette route avant les smoke tests. Les tests unitaires sont exécutés
pendant le build Docker; `scripts/smoke.sh` vérifie ensuite les routes depuis
l'agent Jenkins. Les builds sont parallèles et leurs journaux sont conservés
séparément. Le pipeline exporte aussi la taille Docker de chacune des images
dans `artifacts/image-sizes.csv`.

Un smoke test en échec fait échouer son stage et le build; le bloc `post
always` collecte néanmoins les journaux et les résultats déjà produits. Il
utilise `docker save`, compresse les images en `.tar.gz`, vérifie gzip, produit
`SHA256SUMS.txt` et exécute `sha256sum --check`. Une seule étape Jenkins
archive les artefacts disponibles, y compris après un échec antérieur. Les
images et conteneurs portent un label propre à l'exécution; le nettoyage se
limite à ces ressources, sans suppression par joker.

| Scénario | Résultat observé dans cette session |
|---|---|
| Tests unitaires locaux (Node 22.15.1) | Testés : 6 réussis, 0 échec |
| `scripts/smoke.sh` sur serveur Node local | Testé : PASSED normal; échec forcé retourne bien le code 1 |
| Tag `v1.0.0` — script de validation Jenkins | Testé localement sur le manifeste tagué : accepté et marqueur `1.0.0` créé; job Jenkins non exécuté |
| Tag `v1.0.1` — script de validation Jenkins | Testé localement sur le manifeste tagué : rejeté (`1.0.0` ≠ `1.0.1`) avant Setup/Build; job Jenkins non exécuté |
| Tag court `v1.0` | Filtre configuré pour l'ignorer; résultat Jenkins non exécuté |
| Builds Node 18/20/22, images et tailles | Non exécutés : moteur Docker injoignable |
| Smoke conteneurisé, archives gzip et SHA-256 | Non exécutés : aucune image n'a pu être construite |
| Syntaxe des scripts Bash du Jenkinsfile | Vérifiée localement : 10 blocs passent `bash -n`; validateur Groovy/Jenkins indisponible |

### 8.3 Mise en place et preuves à joindre

Dans Jenkins, créer un Multibranch Pipeline nommé `taskboard-tag`, relier la
source Git, activer **Discover tags**, filtrer les tags `v*` si le plugin le
permet et définir `Jenkinsfile.tag` comme *Script Path*. Attribuer le label
`docker` à un agent Linux disposant de Docker, Node.js et des outils cités plus
haut; modifier le paramètre `DOCKER_AGENT_LABEL` si le label local diffère.
Après publication de ces changements et scan Multibranch, exécuter le tag
`v1.0.0` pour les builds et artefacts réels.

Pour démontrer le rejet de version, utiliser un tag de test pointant vers un
commit dont `app/package.json` porte une autre version; ne pas déplacer ni
réécrire les tags de release existants. La sortie console doit montrer le tag,
la version du manifeste et l'erreur de divergence.

Captures recommandées pour le rapport :

1. Configuration du job `taskboard-tag` montrant la découverte de tags et le
   chemin `Jenkinsfile.tag`.
2. Vue des stages du build réussi `v1.0.0`, incluant les branches parallèles
   Node 18/20/22.
3. Console Output avec le tag et la version du manifeste concordants.
4. Liste des artefacts archivés : archives `.tar.gz`, `SHA256SUMS.txt`,
   `image-sizes.csv`, journaux de build, smoke tests et rapport du pipeline.
5. Contenu de `SHA256SUMS.txt` et sortie positive de `sha256sum --check`.
6. Console Output du build de test en échec montrant explicitement le tag et la
   version divergente, sans erreur Docker préalable.

Les modifications du pipeline ne sont pas commitées ni poussées et aucun tag
distant n'a été changé. Jenkins ne peut donc pas encore exécuter cette version
du Jenkinsfile. Les captures, builds, mesures et artefacts réels restent à
produire sur l'agent configuré; aucun résultat distant n'est affirmé ici.
