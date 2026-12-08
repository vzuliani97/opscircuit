# Ephemeral rehearsal cluster: created, exercised and destroyed in one workflow run (about 30 minutes).
# Differences from ../aws (the production design, never applied): no NAT gateway, no RDS and no KMS key, so
# the run costs cents; two t3.small nodes sit in public subnets with no inbound rule beyond the cluster's own, and the API
# endpoint only accepts the runner's address.
locals {
  # Two fixed zones: a rehearsal does not need the zone list to follow new AWS zones.
  azs = ["${var.region}a", "${var.region}b"]
}

module "vpc" {
  #checkov:skip=CKV_TF_1:Registry module pinned to an exact version; provider hashes are in the lock file
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.7.3"

  name = var.name
  cidr = "10.30.0.0/16"
  azs  = local.azs

  public_subnets          = ["10.30.0.0/20", "10.30.16.0/20"]
  map_public_ip_on_launch = true
  enable_nat_gateway      = false
  enable_dns_hostnames    = true

  public_subnet_tags = { "kubernetes.io/role/elb" = 1 }
}

module "eks" {
  #checkov:skip=CKV_TF_1:Registry module pinned to an exact version; provider hashes are in the lock file
  #checkov:skip=CKV_AWS_39:Public endpoint limited to the runner's /32 by endpoint_public_access_cidrs
  #checkov:skip=CKV_AWS_38:Public endpoint limited to the runner's /32 by endpoint_public_access_cidrs
  #checkov:skip=CKV_AWS_58:No secrets envelope key: the cluster lives for one run and holds no secrets (KMS key would outlive it 7 days)
  source  = "terraform-aws-modules/eks/aws"
  version = "21.29.0"

  name               = var.name
  kubernetes_version = var.kubernetes_version

  endpoint_public_access       = true
  endpoint_public_access_cidrs = var.admin_cidrs

  enable_cluster_creator_admin_permissions = true

  # The sandbox boundary must be on every role Terraform creates (the deploy role cannot create roles without it).
  iam_role_permissions_boundary = var.permissions_boundary_arn

  create_kms_key    = false
  encryption_config = null

  enabled_log_types                      = ["audit"]
  cloudwatch_log_group_retention_in_days = 1

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.public_subnets

  addons = {
    coredns    = {}
    kube-proxy = {}
    vpc-cni = {
      before_compute = true
    }
  }

  eks_managed_node_groups = {
    rehearsal = {
      # The sandbox account is on the AWS free plan, which only launches free-tier instance types
      # (t3.medium spot was refused with InvalidParameterCombination). t3.small fits 11 pods per node; three nodes leave room for Kyverno and Argo CD.
      instance_types                = ["t3.small"]
      capacity_type                 = "ON_DEMAND"
      min_size                      = 1
      max_size                      = 3
      desired_size                  = 3
      iam_role_permissions_boundary = var.permissions_boundary_arn
    }
  }
}
