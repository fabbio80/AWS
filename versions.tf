terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.5"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
    awscc = {
      source  = "hashicorp/awscc"
      version = "~> 1.0"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.9"
    }
  }
}

# AWS Cloud Control provider — used to create the DevOps Agent space (eu-west-1).
provider "awscc" {
  region = var.region
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project       = var.project_name
      ManagedBy     = "terraform"
      Owner         = "frezzfab"
      "auto-delete" = "no"
    }
  }
}


