terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.73.0"
    }
  }
}


locals {
  # AZ names are the region plus a trailing letter (e.g. eu-central-1a -> eu-central-1).
  region = substr(var.availability_zone, 0, length(var.availability_zone) - 1)
}

provider "aws" {
  region = local.region

  default_tags {
    tags = {
      Lab = "SecOps lab"
    }
  }
}
