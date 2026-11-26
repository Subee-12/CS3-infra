data "aws_caller_identity" "current" {}

resource "aws_vpc" "cs3" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = "cs3-vpc" }
}

locals {
  # name => [cidr index, tier]
  subnets = {
    "public-a" = [0, "public"], "public-b" = [1, "public"]
    "eks-a"    = [10, "app"], "eks-b" = [11, "app"]
    "data-a"   = [20, "data"], "data-b" = [21, "data"]
    "ws-a"     = [30, "ws"], "ws-b" = [31, "ws"]
  }
}

resource "aws_subnet" "this" {
  for_each          = local.subnets
  vpc_id            = aws_vpc.cs3.id
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, each.value[0])
  availability_zone = endswith(each.key, "-a") ? var.azs[0] : var.azs[1]
  tags              = { Name = "cs3-${replace(each.key, "eks", "app")}", Tier = each.value[1] }
}

resource "aws_internet_gateway" "cs3" {
  vpc_id = aws_vpc.cs3.id
  tags   = { Name = "cs3-igw" }
}

# One NAT gateway (AZ a) to keep cost low; private tiers only go out through it
resource "aws_eip" "nat" {
  domain = "vpc"
  tags   = { Name = "cs3-nat-eip" }
}

resource "aws_nat_gateway" "cs3" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.this["public-a"].id
  tags          = { Name = "cs3-nat-a" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.cs3.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.cs3.id
  }
  tags = { Name = "cs3-rt-public" }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.cs3.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.cs3.id
  }
  tags = { Name = "cs3-rt-private" }
}

# Data tier gets no internet route at all
resource "aws_route_table" "data" {
  vpc_id = aws_vpc.cs3.id
  tags   = { Name = "cs3-rt-data" }
}

resource "aws_route_table_association" "this" {
  for_each  = aws_subnet.this
  subnet_id = each.value.id
  route_table_id = (
    local.subnets[each.key][1] == "public" ? aws_route_table.public.id :
    local.subnets[each.key][1] == "data" ? aws_route_table.data.id :
    aws_route_table.private.id
  )
}

# Remove all rules from the default SG (nothing may use it)
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.cs3.id
  tags   = { Name = "cs3-default-unused" }
}
