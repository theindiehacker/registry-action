module "network" {
  source  = "registry.theindiehacker.io/networks/standalone/google"
  version = "18.2.0"

  project_id   = var.project_id
  network_name = "main"
  environment  = "production"
}

module "database" {
  source  = "registry.theindiehacker.io/modules/postgres/google//modules/database"
  version = "22.1.0"

  cluster                   = var.cluster
  name                      = "app"
  owner                     = ["serviceAccount:${module.api.service_account_email}"]
  terraform_service_account = "terraform@${var.project_id}.iam.gserviceaccount.com"
}

module "api" {
  source  = "registry.theindiehacker.io/modules/api/google"
  version = "22.1.0"

  project_id                   = var.project_id
  environment                  = "production"
  network                      = var.network
  container                    = { image = var.image }
  notification_topic           = "projects/${var.project_id}/topics/notification"
  security_policy              = "projects/${var.project_id}/global/securityPolicies/armor"
  deploy_service_account_email = "deploy@${var.project_id}.iam.gserviceaccount.com"
}

module "aws_api" {
  source  = "registry.theindiehacker.io/modules/api/aws"
  version = "22.1.0"

  environment = "production"
  network     = { vpc_id = "vpc-1", subnet_ids = ["subnet-1"] }
  cluster     = { arn = "arn", name = "main", namespace_id = "ns-1", namespace_name = "main" }
  alb         = { arn = "arn", security_group_id = "sg-1" }
  hosts       = ["api.example.com"]
  container   = { image = var.image }
  database    = { host = "db.example.com", port = 5432, name = "app" }
}

variable "project_id" {
  type = string
}

variable "image" {
  type = string
}

variable "network" {
  type = object({ vpc = string, subnets = map(string) })
}

variable "cluster" {
  type = object({
    project_id          = string
    deletion_protection = bool
    name                = string
    instance            = string
    tag_key             = string
    login_role          = string
  })
}
