terraform {
  backend "s3" {
    bucket         = "devops-eks-tfstate-2026"
    key            = "vpc-eks-simple/terraform.tfstate"
    region         = "us-east-1"
    use_lockfile = true
    encrypt        = true
  }
}
