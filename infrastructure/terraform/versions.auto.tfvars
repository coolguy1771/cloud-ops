# Cluster versions — source of truth for HCP Terraform runs (do not set these as
# workspace variables: those take precedence over *.auto.tfvars and drift silently).
# Secrets stay in the gitignored terraform.tfvars / workspace sensitive vars.

# renovate: datasource=github-releases depName=siderolabs/talos
talos_version = "1.14.6"

# renovate: datasource=github-releases depName=kubernetes/kubernetes
kubernetes_version = "1.36.4"
