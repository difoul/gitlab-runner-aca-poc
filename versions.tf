terraform {
  required_version = ">= 1.9" # validations croisées entre variables

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    gitlab = {
      source  = "gitlabhq/gitlab"
      version = "~> 19.0" # rotation_configuration du token ; testé avec 19.6
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.12"
    }
  }

  # PoC : state local. Le state contient le token du runner et le token du scaler :
  # ne le committez pas. Pour l'industrialisation, passez sur un backend azurerm
  # (use_azuread_auth = true) avec un accès restreint.
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

# Authentification GitLab : exportez GITLAB_TOKEN avant terraform plan/apply
# (PAT d'un mainteneur du projet de test, scopes "api" + "create_runner").
provider "gitlab" {
  base_url    = "${local.gitlab_url}/api/v4/"
  cacert_file = var.gitlab_cacert_file
}
