provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Lab     = "security-operations-2"
      Student = var.student_id
    }
  }
}
