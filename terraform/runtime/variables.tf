variable "image_tag" {
  description = "Override the portal image tag; empty = use /cs3/image-tag (set by the app pipeline)"
  type        = string
  default     = ""
}

variable "office_cidrs" {
  description = "Public IP ranges of the office that may open the portal (the workspaces are added automatically)"
  type        = list(string)
}
