terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.70"
    }
  }

  # State in the sandbox state bucket; the workflow passes bucket, key and region with -backend-config.
  backend "s3" {
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project     = "opscircuit"
      Environment = "portfolio-sandbox"
      Owner       = "vzuliani97"
      ExpiresAt   = var.expires_at
      RunId       = var.run_id
      ManagedBy   = "terraform"
    }
  }
}
