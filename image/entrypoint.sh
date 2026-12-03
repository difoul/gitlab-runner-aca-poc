#!/usr/bin/env bash
# Runner éphémère : prend UN job CI, l'exécute, puis le conteneur s'arrête.
# NB : le Container Apps Job impose sa propre commande (container_app_job.tf) ; ce script
# en est l'équivalent pour lancer l'image à la main (docker run). Mêmes variables.
set -euo pipefail

: "${CI_SERVER_URL:?CI_SERVER_URL manquant}"
: "${CI_SERVER_TOKEN:?CI_SERVER_TOKEN manquant}"
CONFIG=/tmp/gitlab-runner/config.toml
NAME="aca-local-$(hostname)"

echo "Démarrage runner éphémère ${NAME} -> ${CI_SERVER_URL} (attente max ${RUNNER_WAIT_TIMEOUT:-120}s)"

# register lit le token dans CI_SERVER_TOKEN (pas de --token : visible dans ps).
mkdir -p "$(dirname "$CONFIG")"
gitlab-runner register --non-interactive \
  --config "$CONFIG" \
  --url "$CI_SERVER_URL" \
  --name "$NAME" \
  --executor shell \
  --builds-dir "${RUNNER_BUILDS_DIR:-/tmp/builds}"

# Les jobs (exécuteur shell) héritent de l'environnement : on retire le token.
unset CI_SERVER_TOKEN
exec gitlab-runner run-single \
  --config "$CONFIG" \
  --runner "$NAME" \
  --max-builds 1 \
  --wait-timeout "${RUNNER_WAIT_TIMEOUT:-120}"
