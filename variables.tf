# ---------------------------------------------------------------------------
# Azure
# ---------------------------------------------------------------------------
variable "subscription_id" {
  description = "Souscription où sont créées les ressources du PoC."
  type        = string
}

variable "location" {
  description = "Région Azure (doit être celle de l'environnement Container Apps)."
  type        = string
  default     = "francecentral"
}

variable "name_prefix" {
  description = "Préfixe court des ressources (minuscules, chiffres, tirets ; 12 caractères max)."
  type        = string
  default     = "poc"

  validation {
    condition     = can(regex("^[a-z0-9-]{2,12}$", var.name_prefix))
    error_message = "name_prefix : 2 à 12 caractères, minuscules, chiffres ou tirets."
  }
}

variable "resource_group_name" {
  description = "Resource group créé pour le PoC (identité, Key Vault, Container Apps Job)."
  type        = string
  default     = "rg-gitlab-runner-poc"
}

variable "container_app_environment_name" {
  description = "Nom de l'environnement Container Apps EXISTANT (celui de votre PoC, qui joint déjà GitLab)."
  type        = string
}

variable "container_app_environment_resource_group" {
  description = "Resource group de l'environnement Container Apps existant."
  type        = string
}

variable "workload_profile_name" {
  description = "Profil de charge si l'environnement utilise des workload profiles (ex. \"Consumption\"). null sinon."
  type        = string
  default     = null
}

variable "acr_name" {
  description = "Nom de l'Azure Container Registry EXISTANT qui contient l'image du runner."
  type        = string
}

variable "acr_resource_group" {
  description = "Resource group de l'ACR."
  type        = string
}

variable "runner_image" {
  description = "Image du runner dans l'ACR, sans le serveur (ex. gitlab-runner-azure:0.1.0). Toute image contenant gitlab-runner convient : le Job impose la commande run-single, l'ENTRYPOINT de l'image est ignoré."
  type        = string
  default     = "gitlab-runner-azure:0.1.0"
}

variable "runner_executor" {
  description = <<-EOT
    Exécuteur gitlab-runner. Avec runner_template_config, mettre la valeur `executor` du modèle :
    `register` l'exige sur la ligne de commande et ne la lit pas dans le modèle.
    Container Apps n'a pas de démon Docker : "docker" ne fonctionne pas ; "kubernetes" seulement si
    le conteneur joint l'API du cluster cible (les jobs tournent alors dans ses pods).
  EOT
  type        = string
  default     = "shell"

  validation {
    condition     = contains(["shell", "kubernetes", "custom", "ssh", "docker", "docker+machine", "docker-autoscaler", "instance"], var.runner_executor)
    error_message = "runner_executor : exécuteur gitlab-runner inconnu."
  }
}

variable "runner_template_config" {
  description = <<-EOT
    Chemin, DANS l'image, du modèle de configuration utilisé par l'image d'entreprise en mode service
    (option `gitlab-runner register --template-config`). Si défini, le conteneur fait
    `register --template-config` puis `run-single --config`, ce qui applique les mêmes réglages
    (environment, pre_build_script, builds_dir…) qu'en mode service. null = run-single direct.
    Le modèle doit contenir exactement un bloc [[runners]]. runner_executor doit valoir son `executor`.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.runner_template_config == null || can(regex("^/[A-Za-z0-9._/-]+$", var.runner_template_config))
    error_message = "runner_template_config : chemin absolu, sans espace ni caractère spécial."
  }
}

variable "runner_builds_dir" {
  description = "Répertoire de build du runner (exécuteur shell), sans modèle de configuration. Avec runner_template_config, c'est le builds_dir du modèle qui s'applique. Doit être inscriptible par l'utilisateur de l'image."
  type        = string
  default     = "/tmp/builds"
}

variable "cpu" {
  description = "vCPU par exécution."
  type        = number
  default     = 1
}

variable "memory" {
  description = "Mémoire par exécution (doit correspondre au ratio CPU de Container Apps, ex. 1 vCPU => 2Gi)."
  type        = string
  default     = "2Gi"
}

variable "test_role_scope_id" {
  description = "Optionnel : scope (ID ARM) sur lequel donner un rôle à l'identité pour tester az login (ex. un RG de test). null = aucun rôle."
  type        = string
  default     = null
}

variable "test_role_name" {
  description = "Rôle donné sur test_role_scope_id."
  type        = string
  default     = "Reader"
}

variable "tags" {
  description = "Tags Azure."
  type        = map(string)
  default = {
    usage = "poc-gitlab-runner-aca"
  }
}

# ---------------------------------------------------------------------------
# GitLab
# ---------------------------------------------------------------------------
variable "gitlab_url" {
  description = "URL de base de GitLab, sans /api/v4, AVEC le sous-chemin s'il existe (ex. https://serveur.interne/gitlab). Doit être identique à l'url des runners permanents (external_url de GitLab) : sans le sous-chemin, certaines routes répondent mais l'upload d'artefacts renvoie 404."
  type        = string

  validation {
    condition     = can(regex("^https://[^/]+(/.*)?$", var.gitlab_url)) && !can(regex("/api/v4/?$", var.gitlab_url))
    error_message = "gitlab_url : URL https:// de base de GitLab (avec le sous-chemin éventuel), sans /api/v4."
  }
}

variable "gitlab_cacert_file" {
  description = "Chemin local du certificat de la CA interne, si GitLab n'utilise pas une CA publique (utilisé par le provider Terraform). null sinon."
  type        = string
  default     = null
}

variable "gitlab_project_id" {
  description = "ID numérique du projet GitLab de test auquel le runner est rattaché."
  type        = number
}

variable "runner_tags" {
  description = "Tags du runner. Les jobs de test doivent porter ces tags. KEDA ne compte que les jobs pending qui les portent tous."
  type        = list(string)
  default     = ["azure-poc"]

  validation {
    # Les tags sont injectés dans une expression GJSON : pas de guillemets ni de caractères spéciaux.
    condition     = length(var.runner_tags) > 0 && alltrue([for t in var.runner_tags : can(regex("^[A-Za-z0-9._-]+$", t))])
    error_message = "runner_tags : au moins un tag, composé uniquement de lettres, chiffres, '.', '_' ou '-'."
  }
}

variable "runner_protected" {
  description = "true = le runner ne prend que les jobs des branches/tags protégés."
  type        = bool
  default     = false
}

variable "scaler_token_validity_days" {
  description = "Durée de validité du token GitLab (read_api) utilisé par le scaler. Il est recréé lors d'un terraform apply lancé dans les 7 jours avant son expiration."
  type        = number
  default     = 30

  validation {
    condition     = var.scaler_token_validity_days > 7 && var.scaler_token_validity_days <= 365
    error_message = "scaler_token_validity_days : entre 8 et 365 jours (rotation 7 jours avant expiration)."
  }
}

# ---------------------------------------------------------------------------
# Déclenchement à la demande (KEDA)
# ---------------------------------------------------------------------------
variable "scaler_timeout_seconds" {
  description = "Délai maximal de la requête HTTP de KEDA vers l'API GitLab."
  type        = number
  default     = 10
}

variable "scaler_unsafe_ssl" {
  description = "true = KEDA ne vérifie pas le certificat TLS de GitLab. Uniquement pour diagnostiquer un problème de CA interne, jamais en cible."
  type        = bool
  default     = false
}

variable "polling_interval_seconds" {
  description = "Fréquence d'interrogation de GitLab par KEDA."
  type        = number
  default     = 30
}

variable "max_executions" {
  description = "Nombre maximum d'exécutions simultanées (= jobs CI en parallèle)."
  type        = number
  default     = 5
}

variable "replica_timeout_seconds" {
  description = "Durée maximale d'une exécution Container Apps. Le timeout maximal des jobs GitLab vaut cette valeur moins replica_timeout_margin_seconds."
  type        = number
  default     = 3600
}

variable "replica_timeout_margin_seconds" {
  description = "Marge entre la fin maximale d'un job GitLab et l'arrêt forcé du conteneur (démarrage, register, upload des artefacts)."
  type        = number
  default     = 300

  validation {
    # GitLab impose un maximum_timeout d'au moins 600 s.
    condition     = var.replica_timeout_margin_seconds >= 60 && var.replica_timeout_seconds - var.replica_timeout_margin_seconds >= 600
    error_message = "Il faut replica_timeout_margin_seconds >= 60 et replica_timeout_seconds - replica_timeout_margin_seconds >= 600 (minimum GitLab)."
  }
}

variable "runner_wait_timeout_seconds" {
  description = "Temps pendant lequel un conteneur attend un job avant de s'arrêter s'il n'en reçoit aucun."
  type        = number
  default     = 120
}
