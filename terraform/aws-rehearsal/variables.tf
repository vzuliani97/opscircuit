variable "region" {
  description = "Sandbox region"
  type        = string
}

variable "name" {
  description = "Cluster name; one rehearsal cluster at a time"
  type        = string
  default     = "opscircuit-rehearsal"
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version (standard support only)"
  type        = string
  default     = "1.34"
}

variable "permissions_boundary_arn" {
  description = "Sandbox permissions boundary every IAM role created here must carry"
  type        = string
}

variable "expires_at" {
  description = "ExpiresAt tag: the date by which nothing from this stack may exist"
  type        = string
}

variable "run_id" {
  description = "GitHub run that created the resources"
  type        = string
}

variable "admin_cidrs" {
  description = "CIDRs allowed to reach the public API endpoint (the runner's /32)"
  type        = list(string)
}
