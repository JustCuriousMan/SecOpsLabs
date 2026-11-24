locals {
  name = "lab2-${var.student_id}"
}

resource "aws_vpc" "lab" {
  cidr_block           = "10.72.0.0/24"
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = local.name }
}

resource "aws_subnet" "lab" {
  vpc_id            = aws_vpc.lab.id
  cidr_block        = cidrsubnet(aws_vpc.lab.cidr_block, 2, 0)
  availability_zone = var.availability_zone
  tags              = { Name = local.name }
}

locals {
  # Static addressing: every bootstrap script needs its peers' addresses at plan time
  # (the Wazuh manager IP, the TheHive proxy IP, ...), so each role gets a fixed host
  # offset in the subnet instead of waiting on AWS-assigned addresses.
  addresses = {
    wazuh   = cidrhost(aws_subnet.lab.cidr_block, 10)
    thehive = cidrhost(aws_subnet.lab.cidr_block, 11)
    windows = cidrhost(aws_subnet.lab.cidr_block, 12)
    linux   = cidrhost(aws_subnet.lab.cidr_block, 13)
  }
}

resource "aws_internet_gateway" "lab" {
  vpc_id = aws_vpc.lab.id
  tags   = { Name = local.name }
}

resource "aws_route_table" "lab" {
  vpc_id = aws_vpc.lab.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.lab.id
  }

  tags = { Name = local.name }
}

resource "aws_route_table_association" "lab" {
  subnet_id      = aws_subnet.lab.id
  route_table_id = aws_route_table.lab.id
}

resource "aws_security_group" "lab" {
  name_prefix = "${local.name}-"
  description = "Unrestricted traffic within the student lab subnet"
  vpc_id      = aws_vpc.lab.id
  tags        = { Name = local.name }
}

resource "aws_vpc_security_group_ingress_rule" "subnet" {
  security_group_id = aws_security_group.lab.id
  cidr_ipv4         = aws_subnet.lab.cidr_block
  ip_protocol       = "-1"
}

resource "aws_vpc_security_group_egress_rule" "outbound" {
  security_group_id = aws_security_group.lab.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}
