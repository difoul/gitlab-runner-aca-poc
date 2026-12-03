# ---------------------------------------------------------------------------
# Règle de déclenchement KEDA : scaler "metrics-api"
#
# KEDA ne fournit PAS de scaler GitLab (vérifié dans les sources v2.20.2 et main :
# seuls github-runner et forgejo-runner existent). On interroge donc l'API jobs
# de GitLab avec le scaler générique metrics-api.
#
# Paramètres vérifiés dans pkg/scalers/metrics_api_scaler.go et
# pkg/scalers/authentication/authentication_types.go (KEDA v2.20.2) :
#   - url, format, valueLocation, targetValue, activationTargetValue, unsafeSsl,
#     timeout : métadonnées du trigger ;
#   - authMode, method, keyParamName : métadonnées OU paramètres d'auth ;
#   - apiKey : fourni par le secret du Job (trigger_parameter = "apiKey").
# ---------------------------------------------------------------------------
locals {
  # GJSON (gjson v1.19.0 dans KEDA 2.20.2) : on ne garde que les jobs pending dont
  # tag_list contient TOUS les tags du runner, puis "|#" donne le nombre d'éléments.
  # Exemple avec ["azure-poc"] : #(tag_list.#(=="azure-poc"))#|#
  # Un tableau vide renvoie 0 (type Number), ce qui n'active pas le scaler.
  scaler_value_location = join("|", concat(
    [for t in var.runner_tags : "#(tag_list.#(==\"${t}\"))#"],
    ["#"],
  ))

  scaler_metadata = {
    url                   = "${local.gitlab_url}/api/v4/projects/${var.gitlab_project_id}/jobs?scope%5B%5D=pending&per_page=100"
    format                = "json"
    valueLocation         = local.scaler_value_location
    targetValue           = "1" # 1 job pending = 1 exécution
    activationTargetValue = "0" # active dès que la valeur est > 0
    authMode              = "apiKey"
    method                = "header"
    keyParamName          = "PRIVATE-TOKEN" # sinon KEDA envoie X-API-KEY, refusé par GitLab
    timeout               = "${var.scaler_timeout_seconds}s"
    unsafeSsl             = tostring(var.scaler_unsafe_ssl)
  }
}

# ---------------------------------------------------------------------------
# Commande du runner (imposée par le Job, l'ENTRYPOINT de l'image est ignoré)
#
# Une image de runner « permanent » lance `gitlab-runner run`, qui ne s'arrête jamais.
# Le Job lance donc, via /bin/sh -c :
#   1. `gitlab-runner register` : écrit un config.toml local et éphémère. Avec un token
#      glrt-, register vérifie le token sans créer de runner dans GitLab.
#      Avec runner_template_config, le modèle de l'image (--template-config) est fusionné :
#      les options CLI l'emportent, le reste (environment, pre_build_script, builds_dir…)
#      vient du modèle. register exige --executor sur la CLI, même si le modèle en
#      définit un : runner_executor doit valoir l'executor du modèle.
#   2. `unset CI_SERVER_TOKEN` : avec l'exécuteur shell, les jobs héritent de
#      l'environnement du runner ; le token n'y est plus visible.
#   3. `exec gitlab-runner run-single --config … --runner …` : 1 job (--max-builds 1)
#      ou arrêt après --wait-timeout secondes sans job.
#
# Le token n'est jamais passé en --token (visible dans ps) : register le lit dans
# CI_SERVER_TOKEN (env:"CI_SERVER_TOKEN" dans common/config.go).
# run-single ne peut pas lire le modèle directement : avec --config/--runner il prend
# TOUTE sa configuration dans le fichier (URL et token compris), et un modèle n'a pas
# de token. D'où l'étape register.
# Réglages non secrets en ARGUMENTS : RUNNER_EXECUTOR n'est pas lu par toutes les
# images (constaté : « FATAL Missing Executor »).
# ---------------------------------------------------------------------------
locals {
  runner_local_name  = "aca-${local.name}"
  runner_config_file = "/tmp/gitlab-runner/config.toml"

  # Sans modèle, on fixe le répertoire de build ; avec modèle, c'est le sien qui s'applique
  # (une option CLI l'écraserait).
  runner_register_extra = var.runner_template_config == null ? "--builds-dir '${var.runner_builds_dir}'" : "--template-config '${var.runner_template_config}'"

  runner_command = ["/bin/sh", "-c"]
  runner_args = [<<-EOT
    set -eu
    mkdir -p "$(dirname '${local.runner_config_file}')"
    gitlab-runner register --non-interactive \
      --config '${local.runner_config_file}' \
      --url "$CI_SERVER_URL" \
      --name '${local.runner_local_name}' \
      --executor '${var.runner_executor}' \
      ${local.runner_register_extra}
    unset CI_SERVER_TOKEN
    exec gitlab-runner run-single \
      --config '${local.runner_config_file}' \
      --runner '${local.runner_local_name}' \
      --max-builds 1 \
      --wait-timeout ${var.runner_wait_timeout_seconds}
  EOT
  ]
}

# ---------------------------------------------------------------------------
# Container Apps Job : 0 conteneur au repos, 1 exécution = 1 job CI.
# ---------------------------------------------------------------------------
resource "azurerm_container_app_job" "runner" {
  name                         = "job-${local.name}"
  location                     = azurerm_resource_group.this.location
  resource_group_name          = azurerm_resource_group.this.name
  container_app_environment_id = data.azurerm_container_app_environment.this.id
  workload_profile_name        = var.workload_profile_name

  replica_timeout_in_seconds = var.replica_timeout_seconds
  replica_retry_limit        = 0 # un job CI échoué ne doit pas être rejoué par Azure

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.runner.id]
  }

  registry {
    server   = data.azurerm_container_registry.this.login_server
    identity = azurerm_user_assigned_identity.runner.id
  }

  secret {
    name                = "runner-token"
    key_vault_secret_id = azurerm_key_vault_secret.runner_token.versionless_id
    identity            = azurerm_user_assigned_identity.runner.id
  }

  secret {
    name                = "gitlab-api-token"
    key_vault_secret_id = azurerm_key_vault_secret.scaler_token.versionless_id
    identity            = azurerm_user_assigned_identity.runner.id
  }

  event_trigger_config {
    parallelism              = 1
    replica_completion_count = 1

    scale {
      min_executions              = 0
      max_executions              = var.max_executions
      polling_interval_in_seconds = var.polling_interval_seconds

      rules {
        name             = "gitlab-pending-jobs"
        custom_rule_type = "metrics-api"
        metadata         = local.scaler_metadata

        authentication {
          secret_name       = "gitlab-api-token"
          trigger_parameter = "apiKey"
        }
      }
    }
  }

  template {
    container {
      name   = "gitlab-runner"
      image  = local.image
      cpu    = var.cpu
      memory = var.memory

      # Commande imposée par le Job, quel que soit l'ENTRYPOINT de l'image
      # (voir local.runner_command / local.runner_args). L'image doit fournir /bin/sh.
      command = local.runner_command
      args    = local.runner_args

      # --- GitLab ---
      env {
        name  = "CI_SERVER_URL"
        value = local.gitlab_url
      }
      env {
        name        = "CI_SERVER_TOKEN"
        secret_name = "runner-token"
      }

      # --- Azure : les jobs n'ont rien à configurer ---
      env {
        name  = "AZURE_CLIENT_ID"
        value = azurerm_user_assigned_identity.runner.client_id
      }
      env {
        name  = "ARM_CLIENT_ID"
        value = azurerm_user_assigned_identity.runner.client_id
      }
      env {
        name  = "ARM_TENANT_ID"
        value = data.azurerm_client_config.current.tenant_id
      }
      env {
        name  = "ARM_SUBSCRIPTION_ID"
        value = var.subscription_id
      }
      # Terraform passe par la session az CLI (cf. limite du provider azurerm
      # avec l'endpoint d'identité de Container Apps).
      env {
        name  = "ARM_USE_CLI"
        value = "true"
      }
      env {
        name  = "ARM_USE_MSI"
        value = "false"
      }
    }
  }

  tags = var.tags

  depends_on = [time_sleep.wait_runner_rbac]
}
