FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bash ca-certificates curl git gnupg jq lsb-release unzip \
 # Azure CLI
 && curl -sL https://aka.ms/InstallAzureCLIDeb | bash \
 # GitLab Runner
 && curl -sL https://packages.gitlab.com/install/repositories/runner/gitlab-runner/script.deb.sh | bash \
 && apt-get install -y --no-install-recommends gitlab-runner \
 # Terraform
 && curl -fsSL https://apt.releases.hashicorp.com/gpg | gpg --dearmor -o /usr/share/keyrings/hashicorp.gpg \
 && echo "deb [signed-by=/usr/share/keyrings/hashicorp.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" \
      > /etc/apt/sources.list.d/hashicorp.list \
 && apt-get update && apt-get install -y --no-install-recommends terraform \
 && rm -rf /var/lib/apt/lists/*

# Si GitLab utilise une CA interne, décommentez et placez le certificat à côté du Dockerfile :
# COPY ca-interne.crt /usr/local/share/ca-certificates/ca-interne.crt
# RUN update-ca-certificates

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
