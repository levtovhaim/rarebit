output "cluster_name" {
  description = "The cluster's name, for `aws eks update-kubeconfig --name`."
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "The Kubernetes API's URL."
  value       = module.eks.cluster_endpoint
}

output "node_security_group_id" {
  description = "The nodes' security group."
  value       = module.eks.node_security_group_id
}

output "lb_controller_role_arn" {
  description = "The AWS Load Balancer Controller's IAM role, assumed through Pod Identity by aws-load-balancer-controller/aws-load-balancer-controller."
  value       = module.lb_controller_pod_identity.iam_role_arn
}

output "karpenter_queue_name" {
  description = "The SQS queue Karpenter reads interruptions from (settings.interruptionQueue in deploy/platform/karpenter)."
  value       = module.karpenter.queue_name
}

output "karpenter_node_role_name" {
  description = "The IAM role Karpenter's nodes run with (spec.role in deploy/platform/karpenter-nodes)."
  value       = module.karpenter.node_iam_role_name
}
