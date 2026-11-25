// Terraform version, AWS provider, and remote S3 state configuration.
terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = ">= 4.0"
    }
  }

  backend "s3" {
    bucket = "gitops-tf"
    key    = "vprofile/eks/terraform.tfstate"
    region = "us-east-1"
  }
}
