locals {
  cloudflare_account_id = data.cloudflare_zone.main.account.id
  admin_hostname        = var.cloudflare_zone
  admin_page_uri        = "${local.admin_hostname}/admin.html"
  admin_api_uri         = "${local.admin_hostname}/api/admin/*"
}

# Single Access app so one email OTP session covers both the page and API calls.
resource "cloudflare_zero_trust_access_application" "admin" {
  account_id = local.cloudflare_account_id
  name       = "Wine Knot Admin"
  type       = "self_hosted"
  domain     = local.admin_page_uri

  session_duration     = "24h"
  app_launcher_visible = false

  destinations = [
    {
      type = "public"
      uri  = local.admin_page_uri
    },
    {
      type = "public"
      uri  = local.admin_api_uri
    },
  ]

  # Provider 5 attaches app policies here. A standalone policy resource with
  # application_id no longer exists, and applying without this list detaches
  # every policy from the admin app.
  policies = [
    {
      name       = "Allowed admins — email OTP"
      decision   = "allow"
      precedence = 1
      include = [
        for email in var.admin_allowed_emails : {
          email = { email = email }
        }
      ]
    }
  ]
}

# Forget the v4 app-scoped policy without deleting it in Cloudflare. The
# application update above re-states the same allow rule inline.
removed {
  from = cloudflare_zero_trust_access_policy.admin_allowed

  lifecycle {
    destroy = false
  }
}
