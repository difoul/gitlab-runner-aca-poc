# PoC – Runners GitLab éphémères sur Azure Container Apps Jobs

Objectif : vérifier qu'un job CI GitLab **démarre un conteneur à la demande**
(Container Apps Job déclenché par KEDA), que ce conteneur exécute **un seul** job
avec l'**identité managée**, puis disparaît.

```
Job GitLab "pending" ──(KEDA interroge l'API GitLab toutes les 30 s)──► exécution Container Apps Job
   └─ gitlab-runner run-single --max-builds 1 ─► job exécuté (az login --identity) ─► conteneur détruit
```

## Ce que crée ce Terraform

| Ressource | Rôle |
|---|---|
| `rg-gitlab-runner-poc` | Resource group du PoC |
| `id-poc-runner` | Identité user-assigned, **seule** identité du runner |
| Key Vault (RBAC) | Token du runner (`glrt-…`) + token `read_api` du scaler |
| Runner GitLab de projet | Verrouillé sur le projet de test, tags `azure-poc`, sans jobs non tagués |
| Project access token | `read_api` / Reporter, utilisé par KEDA pour compter les jobs pending |
| `job-poc-runner` | Container Apps Job « Event », 0 exécution au repos, max 5. Timeout des jobs GitLab = timeout du conteneur − 300 s |

Rôles donnés à l'identité : `AcrPull` sur l'ACR, `Key Vault Secrets User` **sur ses
deux secrets uniquement**, et optionnellement un rôle de test (`test_role_scope_id`).

Réutilisé (data sources) : l'**environnement Container Apps** et l'**ACR** existants de votre PoC.

## Prérequis

- Terraform ≥ 1.9, Azure CLI, accès réseau à GitLab et Azure depuis le poste qui lance Terraform.
- Droits Azure : créer un RG et des **attributions de rôles** (Owner ou User Access Administrator
  sur la souscription, ou RBAC Administrator), et `AcrPull` assignable sur l'ACR.
- Un **PAT GitLab** d'un mainteneur du projet de test, scopes `api` + `create_runner`
  (utilisé uniquement par Terraform depuis votre poste).
- Un **projet GitLab de test** auquel le runner est rattaché.

## 1. Déclenchement : scaler KEDA `metrics-api`

KEDA **n'a pas de scaler GitLab natif**. Vérifié dans les sources de la v2.20.2 et de `main` :
il n'existe que `github-runner` et `forgejo-runner`. Le Job utilise donc le scaler générique
`metrics-api`, configuré dans `container_app_job.tf` :

| Paramètre | Valeur |
|---|---|
| `url` | `<gitlab>/api/v4/projects/<id>/jobs?scope%5B%5D=pending&per_page=100` |
| `authMode` / `method` / `keyParamName` | `apiKey` / `header` / `PRIVATE-TOKEN` (sans `keyParamName`, KEDA envoie `X-API-KEY`) |
| `apiKey` | secret `gitlab-api-token` du Job (référence Key Vault), via `trigger_parameter = "apiKey"` |
| `valueLocation` | expression GJSON qui compte les jobs pending portant **tous** les `runner_tags`, ex. `#(tag_list.#(=="azure-poc"))#\|#` |
| `targetValue` / `activationTargetValue` | `1` / `0` : 1 job = 1 exécution, rien au repos |
| `timeout` | `scaler_timeout_seconds` (10 s par défaut) |

L'expression GJSON a été testée avec `gjson v1.19.0`, la version embarquée par KEDA 2.20.2.
Elle s'affiche avec `terraform output scaler_value_location`.

Limites :
- Un job dont les tags dépassent ceux du runner (ex. `[azure-poc, gpu]`) est compté, mais le runner
  ne le prend pas. L'exécution s'arrête alors après `runner_wait_timeout_seconds`.
- Un seul projet, et au plus 100 jobs pending comptés.
- **CA interne** : KEDA vérifie le certificat de GitLab avec les CA publiques. Le paramètre `ca` de KEDA
  n'est utilisable qu'avec un certificat client (`cert` + `key` obligatoires en mode `tls`).
  Seul `scaler_unsafe_ssl = true` contourne le problème, et uniquement pour le diagnostic.

## 2. Image du runner

Le Job **impose sa commande** : `gitlab-runner run-single --max-builds 1 --wait-timeout <n>`.
L'`ENTRYPOINT` de l'image est ignoré. On peut donc utiliser l'image du dépôt, ou une image d'entreprise
existante, à condition qu'elle contienne :
- `gitlab-runner` dans le `PATH` ;
- les outils des jobs (az CLI, terraform…) ;
- la CA interne de GitLab dans le magasin système, si GitLab n'a pas de certificat public ;
- un répertoire de build inscriptible (`runner_builds_dir`, `/tmp/builds` par défaut).

Une image de runner « permanent » lance en général `gitlab-runner run`, qui ne s'arrête jamais.
Sans la commande imposée, l'exécution resterait active jusqu'à `replica_timeout_seconds`.

**Séquence lancée par le Job** (`/bin/sh -c`, l'image doit fournir `/bin/sh`) :

```sh
gitlab-runner register --non-interactive --config /tmp/gitlab-runner/config.toml \
  --url "$CI_SERVER_URL" --name aca-<prefix>-runner --executor <runner_executor> \
  --template-config <modèle>          # ou --builds-dir <runner_builds_dir> sans modèle
unset CI_SERVER_TOKEN
exec gitlab-runner run-single --config /tmp/gitlab-runner/config.toml --runner aca-<prefix>-runner \
  --max-builds 1 --wait-timeout <n>
```

- **Image d'entreprise avec modèle** : si l'image fait, en mode service, `register --template-config <fichier>`
  puis `gitlab-runner run`, renseignez `runner_template_config` (chemin **dans l'image**). Les jobs retrouvent
  les réglages du mode service (`environment`, `pre_build_script`, `builds_dir`…). Les options de la ligne
  de commande l'emportent sur le modèle. `register` exige `--executor` et ne le lit pas dans le modèle :
  `runner_executor` doit valoir l'`executor` du modèle (`shell` par défaut).
- `run-single` ne peut pas lire le modèle directement : avec `--config`, il prend toute sa configuration
  dans le fichier, URL et token compris, et un modèle n'a pas de token. D'où l'étape `register`.
- Avec un token `glrt-…`, `register` vérifie le token et écrit le fichier, sans créer de runner.
- **Token** : jamais en `--token` (visible dans `ps`). `register` le lit dans `CI_SERVER_TOKEN`, puis la
  variable est retirée : avec l'exécuteur `shell`, les jobs héritent de l'environnement du runner.

Pour construire l'image du dépôt :

```bash
# Si GitLab utilise une CA interne : copiez le .crt dans ./image et décommentez les lignes du Dockerfile
az acr build -r <acr_name> -t gitlab-runner-azure:0.1.0 ./image
```

## 3. Déployer

```bash
az login
az account set --subscription <subscription_id>
export GITLAB_TOKEN=<PAT api+create_runner>

cp terraform.tfvars.example terraform.tfvars   # puis adaptez
terraform init
terraform apply
```

L'apply inclut deux pauses (60 s et 90 s) pour la propagation RBAC : c'est normal.

## 4. Tester

1. Copiez `example.gitlab-ci.yml` dans le projet de test (en `.gitlab-ci.yml`) et lancez un pipeline.
2. Suivez les exécutions :

```bash
az containerapp job execution list -n job-poc-runner -g rg-gitlab-runner-poc -o table
```

### Ce qu'il faut valider

- [ ] **Scale à zéro** : aucune exécution tant qu'aucun job n'est pending.
- [ ] **Démarrage à la demande** : les 3 jobs `parallel: 3` déclenchent ~3 exécutions.
      Mesurez le délai *pending → running* (≈ intervalle de polling + démarrage du conteneur).
- [ ] **1 exécution = 1 job** : chaque job affiche un `hostname` différent.
- [ ] **Fin propre** : chaque exécution passe à *Succeeded* après le job, sans conteneur résiduel.
- [ ] **Identité managée** : `az login --identity` réussit dans le job.
- [ ] **Exécutions « à vide »** : une exécution peut parfois démarrer sans recevoir de job
      (le job a été pris par une autre) ; elle s'arrête après `runner_wait_timeout_seconds`. Normal.

## 5. Dépannage

| Symptôme | Piste |
|---|---|
| Aucune exécution ne démarre | KEDA ne joint pas GitLab : logs système de l'environnement (Log Analytics, table `ContainerAppSystemLogs_CL`, chercher `KEDA` / le nom du job). Vérifiez DNS et routage vers GitLab **depuis l'environnement**. |
| Erreur TLS / x509 dans les logs KEDA | GitLab utilise une CA interne que KEDA ne connaît pas. Pour diagnostiquer seulement : `scaler_unsafe_ssl = true`. En cible : certificat d'une CA publique sur l'URL API, ou proxy interne. |
| `401` dans les logs KEDA | Token scaler expiré ou mauvais en-tête ; vérifiez le secret `gitlab-api-…` dans Key Vault. |
| `Uploading artifacts as "archive" to coordinator... 404 Not Found` | `gitlab_url` incomplet : il manque le sous-chemin de GitLab (ex. `/gitlab`). Certaines routes de l'API répondent quand même, mais pas l'upload d'artefacts. Mettre exactement l'`external_url` de GitLab (l'`url` des runners permanents). |
| Le job CI est terminé mais l'exécution continue | La commande lancée n'est pas `run-single` (ex. `gitlab-runner run` d'une image d'entreprise). Vérifiez : `az containerapp job show -n job-poc-runner -g rg-gitlab-runner-poc --query "properties.template.containers[0].{command:command,args:args}"`. Le log doit contenir `This runner has processed its build limit, so now exiting`. |
| Exécution démarre mais le job reste pending | Tags du job ≠ `runner_tags`, job non tagué, ou runner protected sur une branche non protégée. Logs de l'exécution : `az containerapp job logs show -n job-poc-runner -g rg-gitlab-runner-poc --execution <nom> --container gitlab-runner`. |
| Échec de pull d'image / de référence Key Vault | Propagation RBAC (relancez `terraform apply`), ou ACR inaccessible depuis l'environnement. |
| `az login --identity` échoue dans le job | Vérifiez `AZURE_CLIENT_ID` et la version d'Azure CLI de l'image. |

## 6. Nettoyer

```bash
terraform destroy   # supprime aussi le runner et le token dans GitLab
```

## Points de sécurité (PoC)

- Le **state Terraform contient le token du runner et le token du scaler** : ne le committez pas.
  En cible : backend `azurerm` avec `use_azuread_auth = true` et accès restreint.
- Le token du scaler (`read_api`, Reporter) expire après `scaler_token_validity_days`. Il est recréé
  par un `terraform apply` lancé dans les 7 jours avant expiration (`rotation_configuration`) :
  **sans apply régulier, KEDA reçoit des 401 et plus aucune exécution ne démarre.**
- **Token du runner et jobs** : avec l'exécuteur `shell`, un job tourne avec le même utilisateur que le
  runner. `CI_SERVER_TOKEN` est retiré de l'environnement, mais le token reste lisible dans
  `/tmp/gitlab-runner/config.toml`. Un job malveillant peut donc le récupérer et prendre d'autres jobs
  de ce runner. Acceptable pour un projet de test ; en cible, à traiter (utilisateur distinct pour les jobs).
- **`scaler_unsafe_ssl = true`** désactive la vérification du certificat de GitLab par KEDA : diagnostic
  uniquement, voir la solution cible pour la CA interne.
- Key Vault est en accès public pour simplifier le PoC ; en cible : private endpoint.
