terraform {
  required_version = ">= 1.5.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.59"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = "devops-eks-vpc"  # vpc_name
  cidr = "10.0.0.0/16"   # vpc_subnete (range of IPs)
  
# EKS requires at least 2 azs for control plane 
# so the vpcs must be 2 vpc and 2 subnets
  azs             = ["us-east-1a", "us-east-1b"]
  private_subnets = ["10.0.1.0/24", "10.0.2.0/24"]
  public_subnets  = ["10.0.101.0/24", "10.0.102.0/24"]

  enable_nat_gateway   = true
  single_nat_gateway   = true
  enable_dns_hostnames = true  
  enable_dns_support   = true

  # These tags tell EKS where to put load balancers
  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"  # put load balancer in public subnet 
  }

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1" # private subnet 
  }

  tags = {
    Terraform   = "true"
    Environment = "dev"
  }
}
