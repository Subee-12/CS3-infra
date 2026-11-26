variable "image_tag" {
  description = "Override the portal image tag; empty = use /cs3/image-tag (set by the app pipeline)"
  type        = string
  default     = ""
}
