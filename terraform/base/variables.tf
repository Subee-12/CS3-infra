variable "vpc_cidr" {
  type    = string
  default = "10.30.0.0/16" # no overlap with cs2-vpc (10.20.0.0/16)
}

variable "azs" {
  type    = list(string)
  default = ["eu-central-1a", "eu-central-1b"]
}

variable "budget_limit_usd" {
  type    = number
  default = 100
}

variable "alert_email" {
  type = string
}

variable "office_hours" {
  description = "Working hours (Europe/Amsterdam) when the environment runs"
  type        = object({ start = number, stop = number })
  default     = { start = 8, stop = 18 }
}
