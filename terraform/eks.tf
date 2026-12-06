module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = "devops-eks"
  kubernetes_version = "1.33"

  endpoint_public_access = true

  # The person who runs terraform apply becomes cluster admin
  enable_cluster_creator_admin_permissions = true

  # Use a normal node group, not EKS Auto Mode
  compute_config = {
    enabled = false
  }

  vpc_id                   = module.vpc.vpc_id          # Create nodes in vpc created from vpc file
  subnet_ids               = module.vpc.private_subnets # Create the Nodes in the private subnet 
  control_plane_subnet_ids = module.vpc.private_subnets

  addons = {
    coredns    = {} # Allow pods to commuinacate with each other using thier name
    kube-proxy = {} # Responsible for networking for pods 
    vpc-cni = {     #
      before_compute = true
    }
    eks-pod-identity-agent = {
      before_compute = true
    }
  }

  eks_managed_node_groups = {
    default = {
      ami_type       = "AL2023_x86_64_STANDARD" #ami of the nodes in node group
      instance_types = ["t3.medium"]

      min_size     = 1
      max_size     = 2
      desired_size = 2
    }
  }

  tags = {
    Terraform   = "true"
    Environment = "dev"
  }
}
