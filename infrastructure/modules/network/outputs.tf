output "vpc_id" {
  description = "ID of the VPC."
  value       = aws_vpc.this.id
}

output "vpc_cidr_block" {
  description = "IPv4 CIDR of the VPC."
  value       = aws_vpc.this.cidr_block
}

output "subnet_ids" {
  description = "Private subnets, one per availability zone, in zone order."
  value       = aws_subnet.private[*].id
}

output "availability_zones" {
  description = "Availability zones of the subnets."
  value       = local.azs
}

output "flow_logs_log_group" {
  description = "CloudWatch Logs group holding the VPC flow logs."
  value       = aws_cloudwatch_log_group.flow_logs.name
}
